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
                displayName: "Test User"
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
                organizationID: testOrganization.id!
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

    @Test("An environment is added and removed, but the default one stays")
    func testAddAndRemoveEnvironments() async throws {
        try await withProjectTestApp { app, _, testOrganization, _, authToken in
            let project = try await TestDataBuilder(db: app.db).createProject(
                name: "Environment Test", description: "Test project", organization: testOrganization,
                environments: ["dev", "staging", "prod"], defaultEnvironment: "dev")
            let path = "/api/projects/\(project.id!)/environments"

            try await app.test(.POST, path) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: authToken)
                try req.content.encode(ProjectEnvironmentRequest(environment: "qa"))
            } afterResponse: { res in
                #expect(res.status == .ok)
                let response = try res.content.decode(ProjectResponse.self)
                #expect(Set(response.environments) == ["dev", "staging", "prod", "qa"])
            }

            try await app.test(.DELETE, "\(path)/staging") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: authToken)
            } afterResponse: { res in
                #expect(res.status == .ok)
                let response = try res.content.decode(ProjectResponse.self)
                #expect(Set(response.environments) == ["dev", "prod", "qa"])
            }

            try await app.test(.DELETE, "\(path)/dev") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: authToken)
            } afterResponse: { res in
                #expect(res.status == .badRequest)
            }
        }
    }

    // MARK: - List Projects Tests

    @Test("Both project lists include the organization's own projects and those in its folders, sorted by name")
    func testListProjects() async throws {
        try await withProjectTestApp { app, _, testOrganization, testOU, authToken in
            let builder = TestDataBuilder(db: app.db)
            _ = try await builder.createProject(name: "Org Project", description: "d", organization: testOrganization)
            _ = try await builder.createProject(name: "Folder Project", description: "d", ou: testOU)

            for path in ["/api/projects", "/api/organizations/\(testOrganization.id!)/projects"] {
                try await app.test(.GET, path) { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: authToken)
                } afterResponse: { res in
                    #expect(res.status == .ok, "\(path)")
                    let projects = try res.content.decode([ProjectResponse].self)
                    #expect(projects.map(\.name) == ["Folder Project", "Org Project"], "\(path)")
                }
            }
        }
    }

    // MARK: - Transfer Project Tests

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
                organizationID: destinationOrg.id!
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
                    if status == .conflict { #expect(res.body.string.contains("remove the access that")) }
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

    @Test("An administrator can delete the policy that keeps a project from moving, and move it intact")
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
                    if status == .conflict { #expect(res.body.string.contains("from the policy '")) }
                }
            }

            try await transfer(expecting: .conflict)
            let list = try await app.send(.GET, "/api/policies?where=security_group/\(group.id)", token: token)
            let policies = try list.content.decode(PagedResponse<AccessPolicyController.Policy>.self).items
            let policy = try #require(policies.first)
            #expect(policies.count == 1)
            let deleted = try await app.send(.DELETE, "/api/policies/\(policy.id)", token: token)
            #expect(deleted.status == .noContent, "\(deleted.body.string)")
            try await transfer(expecting: .ok)
            #expect(try await Project.find(projectID, on: app.db)?.$organization.id == destination.id)
            #expect(try await SecurityGroup.find(group.id, on: app.db)?.$project.id == projectID)
        }
    }

    @Test("Transfer to an org where the user is only a member is forbidden")
    func testTransferToNonAdminOrganizationForbidden() async throws {
        try await withProjectTestApp { app, testUser, testOrganization, _, authToken in
            let destinationOrg = Organization(name: "Member Only Org", description: "User is only a member")
            try await destinationOrg.save(on: app.db)
            try await UserOrganization(
                userID: testUser.id!,
                organizationID: destinationOrg.id!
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
    /// rather than a hand-written controller. This pins the parts of the wire
    /// format that the migration could plausibly have changed.
    @Test("Generated handlers encode timestamps as ISO-8601 and return the standard error envelope")
    func testProjectWireFormat() async throws {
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

            try await app.test(.GET, "/api/projects/\(UUID())") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: authToken)
            } afterResponse: { res in
                #expect(res.status == .notFound)
                let json = try JSONSerialization.jsonObject(with: Data(res.body.string.utf8)) as? [String: Any]
                #expect(json?["error"] as? Bool == true)
                #expect(json?["reason"] as? String == "Project not found")
            }

            // A malformed id is the caller's mistake, not a 500.
            try await app.test(.GET, "/api/projects/not-a-uuid") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: authToken)
            } afterResponse: { res in
                #expect(res.status == .badRequest)
            }
        }
    }
}
