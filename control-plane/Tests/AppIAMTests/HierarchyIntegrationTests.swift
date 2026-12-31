import Testing
import Vapor
import Fluent
import VaporTesting
import AppTestSupport
@testable import App

@Suite("Hierarchy Integration Tests", .serialized, .postgresFixture)
final class HierarchyIntegrationTests {

    // Helper to run tests with fresh app and test data
    func withHierarchyTestApp(_ test: (Application, TestDataBuilder, User, Organization, String) async throws -> Void)
        async throws
    {
        let app = try await Application.makeForTesting()

        do {
            TestFixtureDiagnostics.shared.configuring(app)
            try await configure(app)

            let builder = TestDataBuilder(db: app.db)

            // Create base test data
            let testUser = try await builder.createUser()
            let testOrganization = try await builder.createOrganization()
            try await builder.addUserToOrganization(user: testUser, organization: testOrganization, role: "admin")
            testUser.currentOrganizationId = testOrganization.id
            try await testUser.save(on: app.db)

            let authToken = try await testUser.generateAPIKey(on: app.db)

            TestFixtureDiagnostics.shared.running(app)
            try await test(app, builder, testUser, testOrganization, authToken)
        } catch {
            TestFixtureDiagnostics.shared.report(error, on: app)
            try await app.shutdownForTesting()
            throw error
        }

        try await app.shutdownForTesting()
    }

    // MARK: - Search and Filter Tests

    @Test("Search entities across hierarchy")
    func testHierarchySearch() async throws {
        try await withHierarchyTestApp { app, builder, testUser, testOrganization, authToken in
            // Create test data
            let engineering = try await builder.createOU(
                name: "Engineering",
                description: "Main engineering department",
                organization: testOrganization
            )

            let backend = try await builder.createOU(
                name: "Backend Engineering",
                description: "Backend development team",
                organization: testOrganization,
                parentOU: engineering
            )

            _ = try await builder.createProject(
                name: "API Backend Service",
                description: "Core API service",
                ou: backend
            )

            // Test search
            try await app.test(.GET, "/api/hierarchy/search?q=backend") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: authToken)
            } afterResponse: { res in
                #expect(res.status == .ok)

                let response = try res.content.decode(HierarchySearchResponse.self)
                #expect(response.results.count >= 1)
                #expect(response.totalResults >= 1)
                #expect(response.results.contains { $0.name.lowercased().contains("backend") })
                #expect(response.results.contains { $0.name.lowercased().contains("api") })
            }
        }
    }

    @Test("Global search reserves ten projects per parent kind and excludes VMs")
    func globalSearchLimits() async throws {
        try await withHierarchyTestApp { app, builder, _, org, token in
            let folder = try await builder.createOU(name: "Folder", description: "", organization: org)
            for i in 1...11 {
                _ = try await builder.createProject(name: "Match Root \(i)", description: "", organization: org)
                _ = try await builder.createProject(name: "Match Nested \(i)", description: "", ou: folder)
            }
            let project = try await builder.createProject(name: "Other", description: "", ou: folder)
            _ = try await builder.createVM(name: "match-vm", project: project)

            for (path, count) in [("/api/hierarchy", 20), ("/api/organizations/\(org.id!)", 10)] {
                try await app.test(.GET, "\(path)/search?q=match") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: token)
                } afterResponse: { res in
                    #expect(res.status == .ok)
                    let response = try res.content.decode(HierarchySearchResponse.self)
                    let projects = response.results.filter { $0.type == "project" }
                    #expect(projects.count == count)
                    if response.organizationId == nil {
                        #expect(response.totalResults == 20)
                        #expect(projects.filter { $0.parentId == folder.id }.count == 10)
                        #expect(projects.filter { $0.parentId == org.id }.count == 10)
                    }
                }
            }
        }
    }

    @Test("Both searches report a project with two parent IDs once under its folder")
    func projectWithBothParents() async throws {
        try await withHierarchyTestApp { app, builder, _, org, token in
            let folder = try await builder.createOU(name: "Folder", description: "", organization: org)
            let project = try await builder.createProject(
                name: "Ambiguous", description: "", organization: org, ou: folder)
            for path in ["/api/hierarchy", "/api/organizations/\(org.id!)"] {
                try await app.test(.GET, "\(path)/search?q=ambiguous&type=project") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: token)
                } afterResponse: { res in
                    #expect(res.status == .ok)
                    let response = try res.content.decode(HierarchySearchResponse.self)
                    #expect(response.results.map(\.id) == [project.id!])
                    #expect(response.results.first?.parentId == folder.id)
                    #expect(response.results.first?.parentType == "organizational_unit")
                }
            }
        }
    }

    @Test("Search within one organization reaches folder-scoped projects and VMs")
    func testOrganizationScopedHierarchySearch() async throws {
        try await withHierarchyTestApp { app, builder, _, testOrganization, authToken in
            let platform = try await builder.createOU(
                name: "Platform", description: "Platform group", organization: testOrganization)
            let folderProject = try await builder.createProject(
                name: "Platform Ingress", description: "Folder-scoped", ou: platform)
            _ = try await builder.createProject(
                name: "Ingress Root", description: "Organization-scoped", organization: testOrganization)
            _ = try await builder.createVM(name: "ingress-vm", project: folderProject)

            try await app.test(.GET, "/api/organizations/\(testOrganization.id!)/search?q=ingress") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: authToken)
            } afterResponse: { res in
                #expect(res.status == .ok, "\(res.status): \(res.body.string)")

                let response = try res.content.decode(HierarchySearchResponse.self)
                let names = Set(response.results.map(\.name))
                #expect(names.contains("Platform Ingress"))
                #expect(names.contains("Ingress Root"))
                #expect(names.contains("ingress-vm"))
            }
        }
    }
}
