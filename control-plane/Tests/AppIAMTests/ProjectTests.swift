import Testing
import Vapor
import Fluent
import VaporTesting
import NIOHTTP1
import AppTestSupport
@testable import App

private struct AtomicProjectUpdateRequest: Content {
    let name: String
    let description: String
    let organizationalUnitId: UUID
}

@Suite("Project API Tests", .serialized, .postgresFixture)
final class ProjectTests {

    func withProjectTestApp(_ test: (Application, User, Organization, OrganizationalUnit, String) async throws -> Void)
        async throws
    {
        let app = try await Application.makeForTesting()

        do {
            TestFixtureDiagnostics.shared.configuring(app)
            try await configure(app)

            // Create test user and organization
            let testUser = User(
                username: "testuser",
                email: "test@example.com",
                displayName: "Test User",
                isSystemAdmin: false
            )
            try await testUser.save(on: app.db)

            let testOrganization = Organization(
                name: "Test Organization",
                description: "Test organization for unit tests"
            )
            try await testOrganization.save(on: app.db)

            // Create test OU
            let testOU = OrganizationalUnit(
                name: "Test OU",
                description: "Test organizational unit",
                organizationID: testOrganization.id!,
                path: "",
                depth: 0
            )
            try await testOU.save(on: app.db)
            testOU.path = try await testOU.buildPath(on: app.db)
            try await testOU.save(on: app.db)

            // Add user to organization as admin
            let userOrg = UserOrganization(
                userID: testUser.id!,
                organizationID: testOrganization.id!,
                roleID: IAMRole.admin.seededID
            )
            try await userOrg.save(on: app.db)

            // The admin role binding the API/backfill would have written
            // alongside the membership row — the Cedar evaluator (#482)
            // answers from `role_bindings`.
            try await RoleBindingService.grant(
                principalType: .user, principalID: testUser.id!, role: .admin,
                nodeType: .organization, nodeID: testOrganization.id!, createdBy: nil, on: app.db)

            let authToken = try await testUser.generateAPIKey(on: app.db)

            TestFixtureDiagnostics.shared.running(app)
            try await test(app, testUser, testOrganization, testOU, authToken)
        } catch {
            TestFixtureDiagnostics.shared.report(error, on: app)
            try await app.shutdownForTesting()
            throw error
        }

        try await app.shutdownForTesting()
    }

    @Test("Create project in organization persists org parentage and grants the creator admin")
    func testCreateProjectPersistsOrganizationParentage() async throws {
        try await withProjectTestApp { app, testUser, testOrganization, _, authToken in
            var createdProjectId: UUID?
            try await app.test(.POST, "/api/organizations/\(testOrganization.id!)/projects") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: authToken)
                try req.content.encode(
                    CreateProjectRequest(
                        name: "Perms Project",
                        description: "Project that should get an org tuple",
                        organizationalUnitId: nil,
                        defaultEnvironment: "development",
                        environments: ["development", "staging", "production"]
                    ))
            } afterResponse: { res in
                #expect(res.status == .ok)
                let response = try res.content.decode(ProjectResponse.self)
                createdProjectId = response.id
                #expect(response.name == "Perms Project")
                #expect(response.organizationId == testOrganization.id)
                #expect(response.organizationalUnitId == nil)
                #expect(response.environments.count == 3)
                #expect(response.defaultEnvironment == "development")
            }

            // Parentage must reference the *persisted* project id (issue #267):
            // a mismatch here means project-scoped permissions can't resolve
            // via the org hierarchy and the creating admin gets 403s.
            let projectId = try #require(createdProjectId)
            let savedProject = try await Project.find(projectId, on: app.db)
            let saved = try #require(savedProject)
            #expect(saved.$organization.id == testOrganization.id)
            #expect(saved.path == "/\(testOrganization.id!.uuidString)/\(projectId.uuidString)")

            // The creator gets an explicit admin binding on the new project.
            let bindingCount = try await RoleBinding.query(on: app.db)
                .filter(\.$principalType == IAMPrincipalType.user.rawValue)
                .filter(\.$principalID == testUser.id!)
                .filter(\.$roleID == IAMRole.admin.seededID)
                .filter(\.$nodeType == IAMNodeType.project.rawValue)
                .filter(\.$nodeID == projectId)
                .count()
            #expect(bindingCount == 1)
        }
    }

    @Test("Create project in OU persists the OU as the immediate parent")
    func testCreateProjectInOUPersistsOUParentage() async throws {
        try await withProjectTestApp { app, _, testOrganization, testOU, authToken in
            var createdProjectId: UUID?
            try await app.test(.POST, "/api/organizations/\(testOrganization.id!)/ous/\(testOU.id!)/projects") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: authToken)
                try req.content.encode(
                    CreateProjectRequest(
                        name: "OU Perms Project",
                        description: "OU project that should get an OU parent tuple",
                        organizationalUnitId: nil,
                        defaultEnvironment: "dev",
                        environments: ["dev", "prod"]
                    ))
            } afterResponse: { res in
                #expect(res.status == .ok)
                let response = try res.content.decode(ProjectResponse.self)
                createdProjectId = response.id
                #expect(response.name == "OU Perms Project")
                #expect(response.organizationId == nil)
                #expect(response.organizationalUnitId == testOU.id)
                #expect(response.environments == ["dev", "prod"])
                #expect(response.defaultEnvironment == "dev")
            }

            let projectId = try #require(createdProjectId)
            let savedProject = try await Project.find(projectId, on: app.db)
            let saved = try #require(savedProject)
            // The parent must be the *immediate* parent — the OU, not the root
            // organization — so OU-scoped projects inherit up the OU chain (and
            // OU admins, not just org admins, can manage them). The Cedar
            // hierarchy is built from these columns and the materialized path.
            #expect(saved.$organizationalUnit.id == testOU.id)
            #expect(saved.$organization.id == nil)
            #expect(saved.path == "\(testOU.path)/\(projectId.uuidString)")
        }
    }

    @Test("Create project with invalid parent fails")
    func testCreateProjectWithInvalidParent() async throws {
        try await withProjectTestApp { app, _, testOrganization, testOU, authToken in
            try await app.test(.POST, "/api/organizations/\(testOrganization.id!)/projects") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: authToken)
                try req.content.encode(
                    CreateProjectRequest(
                        name: "Invalid Project",
                        description: "Should fail - organizationalUnitId specified for organization endpoint",
                        organizationalUnitId: testOU.id,
                        defaultEnvironment: nil,
                        environments: nil
                    ))
            } afterResponse: { res in
                #expect(res.status == .badRequest)
            }
        }
    }

    // MARK: - Environment Management Tests

    @Test("Add environment to project")
    func testAddEnvironment() async throws {
        try await withProjectTestApp { app, _, testOrganization, _, authToken in
            let project = Project(
                name: "Environment Test",
                description: "Test project",
                organizationID: testOrganization.id,
                path: ""
            )
            try await project.save(on: app.db)
            project.path = try await project.buildPath(on: app.db)
            try await project.save(on: app.db)

            try await app.test(.POST, "/api/projects/\(project.id!)/environments") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: authToken)
                try req.content.encode(
                    ProjectEnvironmentRequest(
                        environment: "qa"
                    ))
            } afterResponse: { res in
                #expect(res.status == .ok)

                let response = try res.content.decode(ProjectResponse.self)
                #expect(response.environments.contains("qa"))
            }
        }
    }

    @Test("Remove environment from project")
    func testRemoveEnvironment() async throws {
        try await withProjectTestApp { app, _, testOrganization, _, authToken in
            let project = Project(
                name: "Environment Test",
                description: "Test project",
                organizationID: testOrganization.id,
                organizationalUnitID: nil,
                path: "",
                defaultEnvironment: "dev",
                environments: ["dev", "staging", "prod"]
            )
            try await project.save(on: app.db)
            project.path = try await project.buildPath(on: app.db)
            try await project.save(on: app.db)

            try await app.test(.DELETE, "/api/projects/\(project.id!)/environments/staging") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: authToken)
            } afterResponse: { res in
                #expect(res.status == .ok)

                let response = try res.content.decode(ProjectResponse.self)
                #expect(!response.environments.contains("staging"))
                #expect(response.environments.count == 2)
            }
        }
    }

    @Test("Cannot remove an environment used by storage or quota resources")
    func testCannotRemoveEnvironmentWithStorageOrQuotaResources() async throws {
        try await withProjectTestApp { app, testUser, testOrganization, _, authToken in
            let builder = TestDataBuilder(db: app.db)
            let project = try await builder.createProject(
                name: "Protected Environment",
                description: "Environment dependency coverage",
                organization: testOrganization,
                environments: ["dev", "staging"],
                defaultEnvironment: "dev")
            let volume = try await builder.createVolume(
                name: "staging-data",
                project: project,
                environment: "staging",
                createdBy: testUser)

            try await app.test(.DELETE, "/api/projects/\(project.id!)/environments/staging") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: authToken)
            } afterResponse: { res in
                #expect(res.status == .conflict)
                #expect(res.body.string.contains("volumes"))
            }

            try await volume.delete(on: app.db)
            let quota = try await builder.createResourceQuota(
                name: "staging-quota",
                project: project,
                environment: "staging")

            try await app.test(.DELETE, "/api/projects/\(project.id!)/environments/staging") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: authToken)
            } afterResponse: { res in
                #expect(res.status == .conflict)
                #expect(res.body.string.contains("resource quotas"))
            }

            try await quota.delete(on: app.db)
            try await app.test(.DELETE, "/api/projects/\(project.id!)/environments/staging") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: authToken)
            } afterResponse: { res in
                #expect(res.status == .ok)
            }
        }
    }

    @Test("Cannot remove default environment")
    func testCannotRemoveDefaultEnvironment() async throws {
        try await withProjectTestApp { app, _, testOrganization, _, authToken in
            let project = Project(
                name: "Environment Test",
                description: "Test project",
                organizationID: testOrganization.id,
                organizationalUnitID: nil,
                path: "",
                defaultEnvironment: "dev",
                environments: ["dev", "prod"]
            )
            try await project.save(on: app.db)

            try await app.test(.DELETE, "/api/projects/\(project.id!)/environments/dev") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: authToken)
            } afterResponse: { res in
                #expect(res.status == .badRequest)
            }
        }
    }

    // MARK: - List Projects Tests

    @Test("List all projects in organization hierarchy")
    func testListProjects() async throws {
        try await withProjectTestApp { app, _, testOrganization, testOU, authToken in
            // Create projects at different levels
            let orgProject = Project(
                name: "Org Project",
                description: "Organization level project",
                organizationID: testOrganization.id,
                path: ""
            )
            try await orgProject.save(on: app.db)

            let ouProject = Project(
                name: "OU Project",
                description: "OU level project",
                organizationalUnitID: testOU.id,
                path: ""
            )
            try await ouProject.save(on: app.db)

            try await app.test(.GET, "/api/projects") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: authToken)
            } afterResponse: { res in
                #expect(res.status == .ok)

                let projects = try res.content.decode([ProjectResponse].self)
                #expect(projects.count >= 2)
                #expect(projects.contains { $0.name == "Org Project" })
                #expect(projects.contains { $0.name == "OU Project" })
                #expect(projects.map(\.name) == projects.map(\.name).sorted())
            }
        }
    }

    @Test("List organization projects includes OU-scoped projects")
    func testListOrganizationProjectsIncludesOUProjects() async throws {
        try await withProjectTestApp { app, _, testOrganization, testOU, authToken in
            // A project directly on the organization...
            let orgProject = Project(
                name: "Org Project",
                description: "Organization level project",
                organizationID: testOrganization.id,
                path: ""
            )
            try await orgProject.save(on: app.db)

            // ...and one nested under an OU within the same organization.
            let ouProject = Project(
                name: "OU Project",
                description: "OU level project",
                organizationalUnitID: testOU.id,
                path: ""
            )
            try await ouProject.save(on: app.db)

            try await app.test(.GET, "/api/organizations/\(testOrganization.id!)/projects") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: authToken)
            } afterResponse: { res in
                #expect(res.status == .ok)

                let projects = try res.content.decode([ProjectResponse].self)
                // The org-scoped endpoint must surface OU projects too so the
                // project switcher can reach them.
                #expect(projects.contains { $0.name == "Org Project" })
                #expect(projects.contains { $0.name == "OU Project" })
                #expect(projects.map(\.name) == projects.map(\.name).sorted())
            }
        }
    }

    @Test("Project list returns only projects the caller may read, not the org inventory")
    func testListProjectsFiltersPerRow() async throws {
        try await withProjectTestApp { app, _, testOrganization, testOU, _ in
            // Two projects directly in the org.
            let visibleProject = Project(
                name: "Visible Project", description: "member has a binding here",
                organizationID: testOrganization.id, path: "")
            try await visibleProject.save(on: app.db)
            let hiddenProject = Project(
                name: "Hidden Project", description: "member has no binding here",
                organizationID: testOrganization.id, path: "")
            try await hiddenProject.save(on: app.db)

            // A folder project the member also has no binding on — covers the
            // folder-scoped list endpoint (`listFolderProjects`).
            let hiddenFolderProject = Project(
                name: "Hidden Folder Project", description: "member has no binding here",
                organizationalUnitID: testOU.id, path: "")
            try await hiddenFolderProject.save(on: app.db)

            // A bare org member: a membership row and nothing else —
            // under the redesign that grants `org:read` + `project:create`, no
            // project visibility (docs/architecture/iam.md).
            let member = User(
                username: "bare-member", email: "member@example.com",
                displayName: "Bare Member", isSystemAdmin: false)
            try await member.save(on: app.db)
            try await UserOrganization(
                userID: member.id!, organizationID: testOrganization.id!, roleID: nil
            ).save(on: app.db)
            // One explicit project binding — the only project they may read.
            try await RoleBindingService.grant(
                principalType: .user, principalID: member.id!, role: .viewer,
                nodeType: .project, nodeID: visibleProject.id!, createdBy: nil, on: app.db)
            let memberToken = try await member.generateAPIKey(on: app.db)

            // Before STR-113 this handed back every project in the org; now the
            // evaluator decides per row, so the unbound project never appears.
            try await app.test(.GET, "/api/projects") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: memberToken)
            } afterResponse: { res in
                #expect(res.status == .ok)
                let projects = try res.content.decode([ProjectResponse].self)
                #expect(projects.contains { $0.name == "Visible Project" })
                #expect(!projects.contains { $0.name == "Hidden Project" })
            }

            // Same story on the org-scoped list.
            try await app.test(.GET, "/api/organizations/\(testOrganization.id!)/projects") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: memberToken)
            } afterResponse: { res in
                #expect(res.status == .ok)
                let projects = try res.content.decode([ProjectResponse].self)
                #expect(projects.contains { $0.name == "Visible Project" })
                #expect(!projects.contains { $0.name == "Hidden Project" })
            }

            // ...and on the folder-scoped list: the member has no binding in
            // the folder, so it comes back empty rather than leaking the
            // folder's projects.
            try await app.test(
                .GET, "/api/organizations/\(testOrganization.id!)/ous/\(testOU.id!)/projects"
            ) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: memberToken)
            } afterResponse: { res in
                #expect(res.status == .ok)
                let projects = try res.content.decode([ProjectResponse].self)
                #expect(!projects.contains { $0.name == "Hidden Folder Project" })
            }
        }
    }

    // MARK: - Transfer Project Tests

    @Test("Transfer project between OUs")
    func testTransferProject() async throws {
        try await withProjectTestApp { app, _, testOrganization, testOU, authToken in
            // Create another OU
            let targetOU = OrganizationalUnit(
                name: "Target OU",
                description: "Target organizational unit",
                organizationID: testOrganization.id!,
                path: "",
                depth: 0
            )
            try await targetOU.save(on: app.db)

            let project = Project(
                name: "Transfer Test",
                description: "Project to transfer",
                organizationalUnitID: testOU.id,
                path: ""
            )
            try await project.save(on: app.db)

            try await app.test(.POST, "/api/projects/\(project.id!)/transfer") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: authToken)
                try req.content.encode(
                    TransferProjectRequest(
                        organizationId: nil,
                        organizationalUnitId: targetOU.id
                    ))
            } afterResponse: { res in
                #expect(res.status == .ok)

                let response = try res.content.decode(ProjectResponse.self)
                #expect(response.organizationalUnitId == targetOU.id)
            }
        }
    }

    @Test("Project transfer enforces destination network quotas and refreshes both paths")
    func testTransferProjectEnforcesNetworkQuotas() async throws {
        try await withProjectTestApp { app, _, testOrganization, sourceOU, authToken in
            let builder = TestDataBuilder(db: app.db)
            let destinationOU = try await builder.createOU(
                name: "Quota Destination",
                description: "Destination hierarchy",
                organization: testOrganization)
            let sourceProject = try await builder.createProject(
                name: "Transferred Network Project",
                description: "Carries a network into the destination",
                ou: sourceOU)
            _ = try await builder.createNetwork(
                name: "transferred-network", project: sourceProject)
            let destinationProject = try await builder.createProject(
                name: "Existing Destination Project",
                description: "Already consumes the destination quota",
                ou: destinationOU)
            _ = try await builder.createNetwork(
                name: "existing-destination-network", project: destinationProject)

            let sourceQuota = try await builder.createResourceQuota(
                name: "source-networks", maxNetworks: 10, ou: sourceOU)
            let destinationQuota = try await builder.createResourceQuota(
                name: "destination-networks", maxNetworks: 1, ou: destinationOU)
            let sharedOrganizationQuota = try await builder.createResourceQuota(
                name: "shared-organization-networks", maxNetworks: 2,
                organization: testOrganization)
            for quota in [sourceQuota, destinationQuota] {
                try await QuotaEnforcementService.resyncReservations(quota, on: app.db)
                try await quota.save(on: app.db)
                #expect(quota.networkCount == 1)
            }
            try await QuotaEnforcementService.resyncReservations(
                sharedOrganizationQuota, on: app.db)
            try await sharedOrganizationQuota.save(on: app.db)
            #expect(sharedOrganizationQuota.networkCount == 2)

            func transfer() async throws -> HTTPResponseStatus {
                var status = HTTPResponseStatus.internalServerError
                try await app.test(.POST, "/api/projects/\(try sourceProject.requireID())/transfer") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: authToken)
                    try req.content.encode(
                        TransferProjectRequest(
                            organizationId: nil,
                            organizationalUnitId: destinationOU.id))
                } afterResponse: { response in
                    status = response.status
                    if response.status == .forbidden {
                        #expect(response.body.string.contains("Quota 'destination-networks' exceeded"))
                    }
                }
                return status
            }

            #expect(try await transfer() == .forbidden)
            let refusedProject = try #require(
                try await Project.find(sourceProject.id, on: app.db))
            #expect(refusedProject.$organizationalUnit.id == sourceOU.id)
            #expect(try await ResourceQuota.find(sourceQuota.id, on: app.db)?.networkCount == 1)
            #expect(try await ResourceQuota.find(destinationQuota.id, on: app.db)?.networkCount == 1)
            #expect(
                try await ResourceQuota.find(sharedOrganizationQuota.id, on: app.db)?.networkCount == 2)

            destinationQuota.maxNetworks = 2
            try await destinationQuota.save(on: app.db)
            #expect(try await transfer() == .ok)

            let movedProject = try #require(
                try await Project.find(sourceProject.id, on: app.db))
            #expect(movedProject.$organizationalUnit.id == destinationOU.id)
            #expect(try await ResourceQuota.find(sourceQuota.id, on: app.db)?.networkCount == 0)
            #expect(try await ResourceQuota.find(destinationQuota.id, on: app.db)?.networkCount == 2)
            #expect(
                try await ResourceQuota.find(sharedOrganizationQuota.id, on: app.db)?.networkCount == 2)
        }
    }

    @Test("Transfer to another organization reparents the project")
    func testTransferAcrossOrganizationsReparents() async throws {
        try await withProjectTestApp { app, testUser, testOrganization, _, authToken in
            // A second organization the user also administers.
            let destinationOrg = Organization(name: "Destination Org", description: "Transfer target")
            try await destinationOrg.save(on: app.db)
            try await UserOrganization(
                userID: testUser.id!,
                organizationID: destinationOrg.id!,
                roleID: IAMRole.admin.seededID
            ).save(on: app.db)
            try await RoleBindingService.grant(
                principalType: .user, principalID: testUser.id!, role: .admin,
                nodeType: .organization, nodeID: destinationOrg.id!, createdBy: nil, on: app.db)

            let project = Project(
                name: "Cross Org Project",
                description: "Project to move between orgs",
                organizationID: testOrganization.id,
                path: ""
            )
            try await project.save(on: app.db)

            try await app.test(.POST, "/api/projects/\(project.id!)/transfer") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: authToken)
                try req.content.encode(
                    TransferProjectRequest(
                        organizationId: destinationOrg.id,
                        organizationalUnitId: nil
                    ))
            } afterResponse: { res in
                #expect(res.status == .ok)
                let response = try res.content.decode(ProjectResponse.self)
                #expect(response.organizationId == destinationOrg.id)
            }

            // The persisted parentage must now point at the destination org,
            // otherwise destination admins can't resolve project-scoped
            // permissions through the hierarchy the Cedar evaluator builds.
            let movedProject = try await Project.find(project.id!, on: app.db)
            let moved = try #require(movedProject)
            #expect(moved.$organization.id == destinationOrg.id)
            #expect(moved.path == "/\(destinationOrg.id!.uuidString)/\(project.id!.uuidString)")
        }
    }

    @Test("Cross-org moves refuse active project and child bindings, while same-org moves preserve them")
    func transferWithBindings() async throws {
        try await withProjectTestApp { app, user, source, folder, token in
            let builder = TestDataBuilder(db: app.db)
            let destination = try await builder.createOrganization(name: "Destination")
            try await builder.addUserToOrganization(user: user, organization: destination, role: "admin")
            let project = try await builder.createProject(name: "Bound", description: "d", ou: folder)
            let projectID = try project.requireID()
            let network = try await builder.createNetwork(project: project)
            let networkID = try network.requireID()
            let outsider = try await builder.createUser(
                username: "outsider", email: "outsider@example.com", displayName: "Outsider")
            try await builder.addUserToOrganization(user: outsider, organization: source)

            func transfer(to org: Organization, expecting status: HTTPResponseStatus) async throws {
                try await app.test(.POST, "/api/projects/\(projectID)/transfer") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: token)
                    try req.content.encode(TransferProjectRequest(organizationId: org.id, organizationalUnitId: nil))
                } afterResponse: { res in
                    #expect(res.status == status, "\(res.body.string)")
                    if status == .conflict { #expect(res.body.string.contains("role bindings")) }
                }
            }

            let direct = RoleBinding(
                principalType: .user, principalID: try outsider.requireID(), role: .viewer,
                nodeType: .project, nodeID: projectID)
            try await direct.save(on: app.db)
            try await transfer(to: destination, expecting: .conflict)
            #expect(try await Project.find(projectID, on: app.db)?.$organizationalUnit.id == folder.id)
            try await transfer(to: source, expecting: .ok)
            #expect(try await RoleBinding.find(direct.id, on: app.db) != nil)
            try await direct.delete(on: app.db)

            let child = RoleBinding(
                principalType: .user, principalID: try outsider.requireID(), role: .viewer,
                nodeType: .network, nodeID: networkID)
            try await child.save(on: app.db)
            try await transfer(to: destination, expecting: .conflict)
            #expect(try await Project.find(projectID, on: app.db)?.$organization.id == source.id)
            #expect(try await RoleBinding.find(child.id, on: app.db) != nil)
            child.expiresAt = Date(timeIntervalSinceNow: -60)
            try await child.save(on: app.db)
            try await transfer(to: destination, expecting: .ok)
        }
    }

    @Test("An administrator can revoke a creator grant from an older release and transfer the intact project")
    func transferAfterRevokingResourceGrant() async throws {
        try await withProjectTestApp { app, user, source, _, token in
            let builder = TestDataBuilder(db: app.db)
            let destination = try await builder.createOrganization(name: "Destination")
            try await builder.addUserToOrganization(user: user, organization: destination, role: "admin")
            let project = try await builder.createProject(name: "Move", description: "d", organization: source)
            let projectID = try project.requireID()
            let path = "/api/projects/\(projectID)"
            let auth = BearerAuthorization(token: token)
            var created: SecurityGroupResponse?
            try await app.test(.POST, "/api/security-groups") { req in
                req.headers.bearerAuthorization = auth
                try req.content.encode(CreateSecurityGroupRequest(name: "keep", projectId: projectID))
            } afterResponse: { res in
                #expect(res.status == .ok)
                created = try res.content.decode(SecurityGroupResponse.self)
            }
            let group = try #require(created)
            // Creating a resource grants nothing since STR-582, but the grants
            // older releases wrote are still there after an upgrade.
            try await RoleBindingService.grant(
                principalType: .user, principalID: user.requireID(), role: .admin,
                nodeType: .securityGroup, nodeID: group.id, createdBy: user.requireID(), on: app.db)

            func transfer(expecting status: HTTPResponseStatus) async throws {
                try await app.test(.POST, "\(path)/transfer") { req in
                    req.headers.bearerAuthorization = auth
                    try req.content.encode(
                        TransferProjectRequest(organizationId: destination.id, organizationalUnitId: nil))
                } afterResponse: { res in
                    #expect(res.status == status, "\(res.body.string)")
                    if status == .conflict { #expect(res.body.string.contains("resource-bindings")) }
                }
            }

            try await transfer(expecting: .conflict)
            var bindingID: UUID?
            try await app.test(.GET, "\(path)/resource-bindings") { req in
                req.headers.bearerAuthorization = auth
            } afterResponse: { res in
                #expect(res.status == .ok)
                let page = try res.content.decode(PagedResponse<ProjectMemberController.ResourceBinding>.self)
                #expect(page.total == 1)
                let binding = try #require(page.items.first)
                #expect(binding.node == IAMNode(type: .securityGroup, id: group.id))
                #expect(binding.principal.type == .user)
                #expect(binding.principal.id == user.id)
                #expect(binding.roleId == IAMRole.admin.seededID)
                bindingID = binding.id
            }
            let id = try #require(bindingID)
            try await app.test(.DELETE, "\(path)/resource-bindings/\(id)") { req in
                req.headers.bearerAuthorization = auth
            } afterResponse: { res in
                #expect(res.status == .noContent)
            }
            #expect(try await RoleBinding.find(id, on: app.db) == nil)
            try await transfer(expecting: .ok)
            #expect(try await Project.find(projectID, on: app.db)?.$organization.id == destination.id)
            #expect(try await SecurityGroup.find(group.id, on: app.db)?.$project.id == projectID)
        }
    }

    @Test("A move through project update rolls back metadata while source IAM rules reference the subtree")
    func transferWithPolicies() async throws {
        try await withProjectTestApp { app, user, source, folder, token in
            let builder = TestDataBuilder(db: app.db)
            let destination = try await builder.createOrganization(name: "Destination")
            try await builder.addUserToOrganization(user: user, organization: destination, role: "admin")
            let target = try await builder.createOU(name: "Target", description: "d", organization: destination)
            let targetID = try target.requireID()
            let project = try await builder.createProject(name: "Original", description: "d", ou: folder)
            let projectID = try project.requireID()
            let node = IAMNode(type: .project, id: projectID)
            let network = try await builder.createNetwork(project: project)
            let resource = IAMNode(type: .network, id: try network.requireID()).cedarUID.cedarLiteral
            let sourceID = try source.requireID()
            let version = try await PolicySetVersionService.current(on: app.db)

            func move(expecting reason: String?) async throws {
                try await app.test(.PUT, "/api/projects/\(projectID)") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: token)
                    try req.content.encode(
                        AtomicProjectUpdateRequest(
                            name: "Updated", description: "Updated", organizationalUnitId: targetID))
                } afterResponse: { res in
                    if let reason {
                        #expect(res.status == .conflict, "\(res.body.string)")
                        #expect(res.body.string.contains(reason))
                    } else {
                        #expect(res.status == .ok, "\(res.body.string)")
                    }
                }
                let stored = try #require(try await Project.find(projectID, on: app.db))
                #expect(stored.name == (reason == nil ? "Updated" : "Original"))
                #expect(stored.$organizationalUnit.id == (reason == nil ? targetID : folder.id))
                #expect(try await PolicySetVersionService.current(on: app.db) == version)
            }

            let scoped = IAMPolicy(
                name: "source", ownerType: .organization, ownerID: sourceID,
                cedarText: "permit(principal, action, resource == \(resource));", effect: .permit)
            try await scoped.save(on: app.db)
            try await move(expecting: "source organization")
            #expect(try await IAMPolicy.find(scoped.id, on: app.db)?.enabled == true)
            try await scoped.delete(on: app.db)

            let local = IAMPolicy(
                name: "local", ownerType: .project, ownerID: projectID,
                cedarText: "permit(principal, action, resource in \(node.cedarUID.cedarLiteral));",
                effect: .permit, enabled: false)
            try await local.save(on: app.db)
            try await move(expecting: "project policies")
            try await local.delete(on: app.db)

            let roleID = UUID()
            let role = IAMRoleDefinition(
                id: roleID, name: "custom", ownerType: .project, ownerID: projectID,
                cedarText: RoleDescriptor.canonicalPermitText(id: roleID, actions: ["vm:read"]), actions: ["vm:read"])
            try await role.save(on: app.db)
            try await move(expecting: "project roles")
            try await role.delete(on: app.db)

            let sourceRoleID = UUID()
            let permit = RoleDescriptor.canonicalPermitText(id: sourceRoleID, actions: ["vm:read"])
            let sourceRole = IAMRoleDefinition(
                id: sourceRoleID, name: "scoped", ownerType: .organization, ownerID: sourceID,
                cedarText: String(permit.dropLast()) + "\nwhen { resource in \(node.cedarUID.cedarLiteral) };",
                actions: ["vm:read"])
            try await sourceRole.save(on: app.db)
            try await move(expecting: "source organization")
            try await sourceRole.delete(on: app.db)

            let guardrail = try await GuardrailStore.createAuthored(
                name: "ceiling", description: nil, node: IAMNode(type: .organizationalUnit, id: try folder.requireID()),
                cedarText:
                    "forbid(principal, action == Action::\"vm:delete\", resource in \(node.cedarUID.cedarLiteral));",
                createdBy: nil, engine: app.cedarEngine, on: app.db)
            try await move(expecting: "source organization")
            try await guardrail.delete(on: app.db)

            let org = IAMNode(type: .organization, id: sourceID).cedarUID.cedarLiteral
            try await IAMPolicy(
                name: "inherited", ownerType: .organization, ownerID: sourceID,
                cedarText: "permit(principal, action, resource in \(org));", effect: .permit
            ).save(on: app.db)
            let cache = IAMRequestCache()
            _ = try await IAMResourceTree.resolve(node, cache: cache, on: app.db)
            let id = UUID()
            let prepared = try await PolicyStore.prepare(
                id: id, cedarText: "permit(principal, action, resource in \(node.cedarUID.cedarLiteral));",
                ownerType: .organization, ownerID: sourceID, engine: app.cedarEngine, on: app.db)
            try await move(expecting: nil)

            // Writes prepared before the transfer must retry against the new parent.
            do {
                try await app.db.transaction { db in
                    _ = try await PolicyStore.create(
                        id: id, name: "late", description: nil, ownerType: .organization, ownerID: sourceID,
                        prepared: prepared, createdBy: nil, enabled: true, on: db)
                }
                Issue.record("Stale policy accepted")
            } catch let error as Abort {
                #expect(error.status == .conflict)
            }
            do {
                try await RoleBindingService.insertExclusiveGrant(
                    principalType: .user, principalID: try user.requireID(), roleID: IAMRole.viewer.seededID,
                    node: node, createdBy: nil, authorization: cache, on: app.db)
                Issue.record("Stale membership accepted")
            } catch let error as Abort {
                #expect(error.status == .conflict)
            }
            #expect(try await IAMPolicy.find(id, on: app.db) == nil)
            #expect(
                try await RoleBindingService.activeBindings(nodeType: .project, nodeID: projectID, on: app.db).isEmpty)
        }
    }

    @Test("Transfer to an org where the user is only a member is forbidden")
    func testTransferToNonAdminOrganizationForbidden() async throws {
        try await withProjectTestApp { app, testUser, testOrganization, _, authToken in
            let destinationOrg = Organization(name: "Member Only Org", description: "User is only a member")
            try await destinationOrg.save(on: app.db)
            try await UserOrganization(
                userID: testUser.id!,
                organizationID: destinationOrg.id!,
                roleID: nil
            ).save(on: app.db)

            // The user holds no admin binding on the destination org (only a
            // bare membership row), so the destination-org admin check fails;
            // the project-scoped check on the source still passes.

            let project = Project(
                name: "Guarded Project",
                description: "Should not move to a non-admin org",
                organizationID: testOrganization.id,
                path: ""
            )
            try await project.save(on: app.db)

            try await app.test(.POST, "/api/projects/\(project.id!)/transfer") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: authToken)
                try req.content.encode(
                    TransferProjectRequest(
                        organizationId: destinationOrg.id,
                        organizationalUnitId: nil
                    ))
            } afterResponse: { res in
                #expect(res.status == .forbidden)
            }
        }
    }

    // MARK: - Update Project Tests

    @Test("Update project details")
    func testUpdateProject() async throws {
        try await withProjectTestApp { app, _, testOrganization, _, authToken in
            let project = Project(
                name: "Original Name",
                description: "Original description",
                organizationID: testOrganization.id,
                path: ""
            )
            try await project.save(on: app.db)

            try await app.test(.PUT, "/api/projects/\(project.id!)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: authToken)
                try req.content.encode(
                    UpdateProjectRequest(
                        name: "Updated Name",
                        description: "Updated description",
                        defaultEnvironment: "production",
                        environments: nil
                    ))
            } afterResponse: { res in
                #expect(res.status == .ok)

                let response = try res.content.decode(ProjectResponse.self)
                #expect(response.name == "Updated Name")
                #expect(response.description == "Updated description")
                #expect(response.defaultEnvironment == "production")
            }
        }
    }

    @Test("Update project rolls metadata back when its move is refused")
    func testUpdateProjectAndMoveAreAtomic() async throws {
        try await withProjectTestApp { app, _, testOrganization, sourceOU, authToken in
            let builder = TestDataBuilder(db: app.db)
            let destinationOU = try await builder.createOU(
                name: "Atomic Update Destination",
                description: "Rejects the incoming project",
                organization: testOrganization)
            let destinationOUID = try #require(destinationOU.id)
            let project = try await builder.createProject(
                name: "Original Atomic Project",
                description: "Original description",
                ou: sourceOU)
            _ = try await builder.createNetwork(
                name: "moving-network", project: project)
            let destinationProject = try await builder.createProject(
                name: "Destination Consumer",
                description: "Consumes the destination quota",
                ou: destinationOU)
            _ = try await builder.createNetwork(
                name: "destination-network", project: destinationProject)
            let destinationQuota = try await builder.createResourceQuota(
                name: "atomic-destination-networks", maxNetworks: 1, ou: destinationOU)
            try await QuotaEnforcementService.resyncReservations(destinationQuota, on: app.db)
            try await destinationQuota.save(on: app.db)

            try await app.test(.PUT, "/api/projects/\(try project.requireID())") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: authToken)
                try req.content.encode(
                    AtomicProjectUpdateRequest(
                        name: "Partially Applied Name",
                        description: "Partially applied description",
                        organizationalUnitId: destinationOUID
                    ))
            } afterResponse: { res in
                #expect(res.status == .forbidden)
                #expect(res.body.string.contains("atomic-destination-networks"))
            }

            let persisted = try #require(
                try await Project.find(project.id, on: app.db))
            #expect(persisted.name == "Original Atomic Project")
            #expect(persisted.description == "Original description")
            #expect(persisted.$organizationalUnit.id == sourceOU.id)
        }
    }

    // MARK: - Delete Project Tests

    @Test("Delete empty project")
    func testDeleteEmptyProject() async throws {
        try await withProjectTestApp { app, _, testOrganization, _, authToken in
            let project = Project(
                name: "Delete Test",
                description: "Project to be deleted",
                organizationID: testOrganization.id,
                path: ""
            )
            try await project.save(on: app.db)

            try await app.test(.DELETE, "/api/projects/\(project.id!)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: authToken)
            } afterResponse: { res in
                #expect(res.status == .noContent)
            }

            let deletedProject = try await Project.find(project.id, on: app.db)
            #expect(deletedProject == nil)
        }
    }

    @Test("Delete project with its self-referencing default security group")
    func testDeleteProjectWithDefaultSecurityGroup() async throws {
        try await withProjectTestApp { app, _, testOrganization, _, authToken in
            let project = Project(
                name: "Delete Default Group Project",
                description: "The default group's own rules must not block deletion",
                organizationID: testOrganization.id,
                path: ""
            )
            try await project.save(on: app.db)
            let projectID = try project.requireID()

            let group = try await SecurityGroupService.ensureDefaultGroup(
                projectID: projectID, on: app.db)
            let groupID = try group.requireID()
            let rules = try await SecurityGroupRule.query(on: app.db)
                .filter(\.$securityGroup.$id == groupID)
                .all()
            #expect(rules.count == 4)
            #expect(rules.filter { $0.$remoteGroup.id == groupID }.count == 2)

            try await app.test(.DELETE, "/api/projects/\(projectID)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: authToken)
            } afterResponse: { res in
                #expect(res.status == .noContent)
            }

            #expect(try await Project.find(projectID, on: app.db) == nil)
            #expect(try await SecurityGroup.find(groupID, on: app.db) == nil)
            #expect(
                try await SecurityGroupRule.query(on: app.db)
                    .filter(\.$securityGroup.$id == groupID)
                    .count() == 0)
        }
    }

    @Test("Deleting a project refreshes ancestor quotas after its networks cascade")
    func testDeleteProjectRefreshesAncestorNetworkQuotas() async throws {
        try await withProjectTestApp { app, _, testOrganization, testOU, authToken in
            let builder = TestDataBuilder(db: app.db)
            let project = try await builder.createProject(
                name: "Delete Network Project",
                description: "Its networks cascade with it",
                ou: testOU)
            let network = try await builder.createNetwork(
                name: "cascaded-network", project: project)
            let organizationQuota = try await builder.createResourceQuota(
                name: "organization-network-count", organization: testOrganization)
            let ouQuota = try await builder.createResourceQuota(
                name: "ou-network-count", ou: testOU)
            let projectQuota = try await builder.createResourceQuota(
                name: "project-network-count", project: project)

            for quota in [organizationQuota, ouQuota, projectQuota] {
                try await QuotaEnforcementService.resyncReservations(quota, on: app.db)
                try await quota.save(on: app.db)
                #expect(quota.networkCount == 1)
            }

            try await app.test(.DELETE, "/api/projects/\(try project.requireID())") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: authToken)
            } afterResponse: { res in
                #expect(res.status == .noContent)
            }

            #expect(try await LogicalNetwork.find(network.id, on: app.db) == nil)
            #expect(try await ResourceQuota.find(projectQuota.id, on: app.db) == nil)
            let refreshedOrganizationQuota = try #require(
                try await ResourceQuota.find(organizationQuota.id, on: app.db))
            let refreshedOUQuota = try #require(
                try await ResourceQuota.find(ouQuota.id, on: app.db))
            #expect(refreshedOrganizationQuota.networkCount == 0)
            #expect(refreshedOUQuota.networkCount == 0)
        }
    }

    @Test("Delete project with VMs fails")
    func testDeleteProjectWithVMs() async throws {
        try await withProjectTestApp { app, _, testOrganization, _, authToken in
            let project = Project(
                name: "Project with VMs",
                description: "Has VMs",
                organizationID: testOrganization.id,
                path: ""
            )
            try await project.save(on: app.db)

            // Create a VM in the project
            let vm = VM(
                name: "Test VM",
                description: "Test VM",
                image: "test-image",
                projectID: project.id!,
                environment: "development",
                cpu: 2,
                memory: 2 * 1024 * 1024 * 1024,
                disk: 10 * 1024 * 1024 * 1024
            )
            try await vm.save(on: app.db)

            try await app.test(.DELETE, "/api/projects/\(project.id!)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: authToken)
            } afterResponse: { res in
                #expect(res.status == HTTPResponseStatus.conflict)
            }
        }
    }

    @Test("The database refuses to cascade a project delete over a live VM (STR-98)")
    func testProjectDeleteCannotCascadeOverVMs() async throws {
        try await withProjectTestApp { app, _, testOrganization, _, _ in
            let project = Project(
                name: "Racing Project",
                description: "A VM appears between the check and the delete",
                organizationID: testOrganization.id,
                path: ""
            )
            try await project.save(on: app.db)

            // `deleteProject` counts VMs and refuses when any exist, but the
            // count and the delete are not one atomic step and read-committed
            // Postgres will happily commit a VM created in between. This is
            // that VM: the endpoint's guard has already passed, and the delete
            // is about to run. It used to CASCADE — hard-deleting a running
            // VM's row with no `.absent`, no operation, and no audit — and the
            // agent then learned of it only as an absence from the next sync,
            // which meant "destroy". The FK is RESTRICT now, so the delete
            // fails instead and the VM survives.
            let vm = VM(
                name: "Raced VM",
                description: "Created inside the delete window",
                image: "test-image",
                projectID: project.id!,
                environment: "development",
                cpu: 2,
                memory: 2 * 1024 * 1024 * 1024,
                disk: 10 * 1024 * 1024 * 1024
            )
            try await vm.save(on: app.db)

            await #expect(throws: (any Error).self) {
                try await project.delete(on: app.db)
            }

            #expect(try await VM.find(vm.id, on: app.db) != nil)
            #expect(try await Project.find(project.id, on: app.db) != nil)
        }
    }

    @Test("Deleting an organization can't cascade its projects' VMs away either (STR-98)")
    func testOrganizationDeleteCannotCascadeOverVMs() async throws {
        try await withProjectTestApp { app, user, _, _, authToken in
            // A fresh org, since the fixture org is the caller's current one.
            let builder = TestDataBuilder(db: app.db)
            let org = try await builder.createOrganization(name: "Doomed Org")
            try await builder.addUserToOrganization(user: user, organization: org, role: "admin")
            let project = try await builder.createProject(
                name: "Doomed Project", description: "Has a VM", organization: org)
            let vm = try await builder.createVM(name: "survivor-vm", project: project)
            // Pointed at the doomed org, so the refusal can be checked to have
            // happened *before* the delete path clears this.
            user.currentOrganizationId = try org.requireID()
            try await user.save(on: app.db)

            // `projects.organization_id` cascades, so before STR-98 this
            // deleted the VM row outright — one level further up the same
            // silent-destruction path the project endpoint guards.
            try await app.test(.DELETE, "/api/organizations/\(try org.requireID())") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: authToken)
            } afterResponse: { res in
                #expect(res.status == HTTPResponseStatus.conflict)
                // The refusal names what is blocking it: an operator hunting
                // for the workload across a whole org's projects is the
                // difference between a usable error and a constraint dump.
                #expect(res.body.string.contains("Doomed Project"))
            }

            #expect(try await VM.find(vm.id, on: app.db) != nil)
            #expect(try await Organization.find(org.id, on: app.db) != nil)
            // The pre-check runs before the user updates, which are not in the
            // delete's transaction and would otherwise persist through it.
            let refreshed = try await User.find(user.id, on: app.db)
            #expect(refreshed?.currentOrganizationId != nil)
        }
    }

    // MARK: - Generated-handler wire compatibility (#583)

    /// The projects surface is served by handlers generated from `openapi.yaml`
    /// rather than a hand-written controller. These two tests pin the parts of
    /// the wire format that the migration could plausibly have changed:
    /// serialization of dates, and the error envelope.

    @Test("Generated handlers encode timestamps as ISO-8601, like the rest of the API")
    func testProjectTimestampEncoding() async throws {
        try await withProjectTestApp { app, _, testOrganization, _, authToken in
            let project = Project(
                name: "Timestamp Project",
                description: "Checks date encoding",
                organizationID: testOrganization.id,
                path: ""
            )
            try await project.save(on: app.db)

            try await app.test(.GET, "/api/projects/\(project.id!)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: authToken)
            } afterResponse: { res in
                #expect(res.status == .ok)
                let body = res.body.string
                let json = try JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any]
                let createdAt = json?["createdAt"] as? String
                #expect(createdAt != nil, "createdAt should serialize as an ISO-8601 string, got: \(body)")
                if let createdAt {
                    #expect(ISO8601DateFormatter().date(from: createdAt) != nil)
                }
            }
        }
    }

    @Test("Generated handlers return the standard error envelope")
    func testProjectErrorEnvelope() async throws {
        try await withProjectTestApp { app, _, _, _, authToken in
            try await app.test(.GET, "/api/projects/\(UUID())") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: authToken)
            } afterResponse: { res in
                #expect(res.status == .notFound)
                let json = try JSONSerialization.jsonObject(with: Data(res.body.string.utf8)) as? [String: Any]
                #expect(json?["error"] as? Bool == true)
                #expect(json?["reason"] as? String == "Project not found")
            }
        }
    }

    @Test("A malformed project id is rejected with 400, not 500")
    func testProjectMalformedID() async throws {
        try await withProjectTestApp { app, _, _, _, authToken in
            try await app.test(.GET, "/api/projects/not-a-uuid") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: authToken)
            } afterResponse: { res in
                #expect(res.status == .badRequest)
            }
        }
    }
}
