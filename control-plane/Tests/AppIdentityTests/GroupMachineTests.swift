import AppTestSupport
import Fluent
import Foundation
import SQLKit
import Testing
import Vapor
import VaporTesting

@testable import App

/// VMs, sandboxes and service accounts in groups (#2007).
@Suite("Machines in groups", .serialized, .postgresFixture)
struct GroupMachineTests {
    private typealias Name = AccessPolicyController.Name

    private struct Fixture {
        let app: Application
        let builder: TestDataBuilder
        let organization: Organization
        let project: Project
        let admin: User
        let token: String
        let group: Group
        let signer: TestJWTSVIDSigner

        var projectNode: IAMNode { IAMNode(type: .project, id: project.id!) }
        var machines: String { "/api/organizations/\(organization.id!)/groups/\(group.id!)/machines" }

        /// A machine of each kind, as the API names it, and who it acts as.
        func machine(
            _ kind: Name.Kind, in home: Project? = nil, named name: String = "web"
        ) async throws -> (name: Name, principal: IAMPrincipal) {
            let home = home ?? project
            let id: UUID
            let registration: WorkloadRegistration
            let spiffeID = "spiffe://strato.local/\(kind.rawValue)/\(name)"
            switch kind {
            case .virtualMachine:
                id = try await builder.createVM(name: name, project: home).requireID()
                registration = WorkloadRegistration(spiffeID: spiffeID, kind: .workload, vmID: id)
            case .sandbox:
                id = try await builder.createSandbox(name: name, project: home).requireID()
                registration = WorkloadRegistration(spiffeID: spiffeID, kind: .workload, sandboxID: id)
            case .serviceAccount:
                let account = ServiceAccount(name: name, projectID: try home.requireID())
                try await account.save(on: app.db)
                id = try account.requireID()
                registration = WorkloadRegistration(spiffeID: spiffeID, kind: .serviceAccount, serviceAccountID: id)
            default:
                registration = WorkloadRegistration(
                    spiffeID: spiffeID, kind: .workload, organizationID: home.$organization.id, displayName: name)
                try await registration.save(on: app.db)
                let id = try registration.requireID()
                return (Name(type: .workload, id: id), .workload(id))
            }
            try await registration.save(on: app.db)
            return (
                Name(type: kind, id: id), kind == .serviceAccount ? .serviceAccount(id) : .workload(registration.id!)
            )
        }

        func token(of kind: Name.Kind, named name: String = "web") async throws -> String {
            try await signer.sign(
                subject: "spiffe://strato.local/\(kind.rawValue)/\(name)",
                audience: ["spiffe://strato.local/control-plane"])
        }

        @discardableResult
        func send(
            _ method: HTTPMethod, _ path: String, _ body: [String: Any]? = nil, as token: String? = nil
        ) async throws -> TestingHTTPResponse {
            var response: TestingHTTPResponse?
            let data = try body.map { try JSONSerialization.data(withJSONObject: $0) }
            try await app.test(method, path) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token ?? self.token)
                if let data {
                    req.headers.contentType = .json
                    req.body = ByteBuffer(data: data)
                }
            } afterResponse: {
                response = $0
            }
            return try #require(response)
        }

        func add(_ names: Name..., to path: String? = nil, as token: String? = nil) async throws -> TestingHTTPResponse
        {
            try await send(
                .POST, path ?? machines,
                ["machines": names.map { ["type": $0.type.rawValue, "id": $0.id.uuidString] }], as: token)
        }

        func remove(_ name: Name, as token: String? = nil) async throws -> HTTPStatus {
            try await send(.DELETE, "\(machines)/\(name.type.rawValue)/\(name.id)", as: token).status
        }

        func listed() async throws -> [GroupMachineController.Machine] {
            try await send(.GET, machines).content.decode([GroupMachineController.Machine].self)
        }

        func policy(
            _ name: String, _ effect: AccessPolicyEffect, _ permissions: [String], when condition: String? = nil
        ) async throws {
            let body: [String: Any?] = [
                "name": name, "effect": effect.rawValue, "permissions": permissions, "when": condition,
                "who": [["type": "group", "id": group.id!.uuidString]],
                "where": [["type": "project", "id": project.id!.uuidString]],
            ]
            let response = try await send(.POST, "/api/policies", body.compactMapValues { $0 })
            try #require(response.status == .created, "\(response.body.string)")
        }

        func can(_ principal: IAMPrincipal, _ action: String) async throws -> Bool {
            try await WhoCanService.can(
                principalType: principal.type, principalID: principal.id, action: action, node: projectNode,
                app: app, on: app.db)
        }
    }

    private static let kinds: [Name.Kind] = [.virtualMachine, .sandbox, .serviceAccount, .workload]

    private func withFixture(_ test: (Fixture) async throws -> Void) async throws {
        try await withProjectApp(prefix: "machines") { app, builder, project in
            let signer = try TestJWTSVIDSigner()
            app.jwtSVIDAuthorityStore = JWTSVIDAuthorityStore(
                source: MutableJWTAuthoritySource(trustDomain: "strato.local", jwks: signer.jwks),
                audience: "spiffe://strato.local/control-plane", logger: app.logger)
            let group = Group(name: "Night Shift", description: "", organizationID: project.organization.id!)
            try await group.save(on: app.db)
            try await test(
                Fixture(
                    app: app, builder: builder, organization: project.organization, project: project.project,
                    admin: project.user, token: project.token, group: group, signer: signer))
        }
    }

    // MARK: - Access

    @Test("What names a group counts for each kind of machine in it, until the machine leaves", arguments: kinds)
    private func access(_ kind: Name.Kind) async throws {
        try await withFixture { fixture in
            let (name, machine) = try await fixture.machine(kind)
            let (_, other) = try await fixture.machine(kind, named: "other")
            // Without a condition, with one, a role from before policies, and a block.
            try await fixture.policy("reads", .allow, ["vm:read"])
            try await fixture.policy("conditional", .allow, ["volume:read"], when: "true")
            try await insertUnlinkedRoleBinding(
                principalType: .group, principalID: fixture.group.requireID(), role: .editor,
                nodeType: .project, nodeID: fixture.project.requireID(), on: fixture.app.db)
            try await fixture.policy("no-deletes", .block, ["vm:delete"])
            let granted = ["vm:read", "volume:read", "sandbox:create"]

            for action in granted + ["vm:delete"] { #expect(try await !fixture.can(machine, action), "\(action)") }

            #expect(try await fixture.add(name).status == .noContent)
            for action in granted {
                #expect(try await fixture.can(machine, action), "\(action)")
                #expect(try await !fixture.can(other, action), "\(action)")
            }
            #expect(try await !fixture.can(machine, "vm:delete"), "The block reaches it through the group")
            #expect(try await !fixture.can(machine, "org:read"), "A group makes nobody a member")

            #expect(try await fixture.remove(name) == .noContent)
            for action in granted { #expect(try await !fixture.can(machine, action), "\(action)") }
        }
    }

    @Test("A condition from when groups held only people still holds for them")
    func olderCondition() async throws {
        try await withFixture { fixture in
            let member = try await fixture.builder.createUser(username: "mia", email: "mia@example.com")
            try await fixture.builder.addUserToOrganization(
                user: member, organization: fixture.organization, role: "member")
            try await fixture.group.addMember(member.requireID(), on: fixture.app.db)
            let (name, machine) = try await fixture.machine(.serviceAccount)
            #expect(try await fixture.add(name).status == .noContent)

            try await fixture.policy("deletes", .allow, ["vm:delete", "volume:delete"])
            try await fixture.policy("reads", .allow, ["vm:read"], when: "true")
            try await fixture.policy("others-keep-off", .block, ["volume:delete"], when: "true")
            try await fixture.policy("members-keep-off", .block, ["vm:delete"], when: "true")
            // Only a person has organizations, so none of these can be saved today.
            let isMember =
                "principal.memberOfOrgs.contains(Organization::\"\(fixture.organization.id!.uuidString.lowercased())\")"
            for (policy, condition) in [
                ("reads", isMember), ("others-keep-off", "!\(isMember)"), ("members-keep-off", isMember),
            ] {
                try await AccessPolicy.query(on: fixture.app.db).filter(\.$name == policy)
                    .set(\.$condition, to: condition).update()
            }
            let version = try await PolicySetVersionService.current(on: fixture.app.db)
            await fixture.app.cedarPolicySet.rebuild(version: version, on: fixture.app.db)

            let person = IAMPrincipal.user(try member.requireID())
            #expect(try await fixture.can(person, "vm:read"))
            #expect(try await fixture.can(person, "volume:delete"))
            #expect(try await !fixture.can(person, "vm:delete"))
            for action in ["vm:read", "volume:delete", "vm:delete"] {
                #expect(try await !fixture.can(machine, action), "\(action)")
            }
        }
    }

    @Test("A machine in a group uses its access through the API, and lists what the group sees")
    func requests() async throws {
        try await withFixture { fixture in
            let (account, _) = try await fixture.machine(.serviceAccount)
            let vm = try await fixture.builder.createVM(name: "db", project: fixture.project).requireID()
            let token = try await fixture.token(of: .serviceAccount)
            try await fixture.policy("reads", .allow, ["vm:viewer", "serviceaccount:read"])

            #expect(try await fixture.send(.GET, "/api/vms/\(vm)", as: token).status == .forbidden)
            #expect(try await fixture.add(account).status == .noContent)
            #expect(try await fixture.send(.GET, "/api/vms/\(vm)", as: token).status == .ok)
            let list = try await fixture.send(.GET, "/api/vms", as: token)
            #expect(list.body.string.lowercased().contains(vm.uuidString.lowercased()))
            // It is the caller and the resource at once here, and in the group.
            let own = "/api/service-accounts/\(account.id)"
            #expect(try await fixture.send(.GET, own, as: token).status == .ok)
            #expect(try await fixture.send(.DELETE, "/api/vms/\(vm)", as: token).status == .forbidden)
        }
    }

    @Test("Who can do something lists a group's machines next to its people")
    func whoCan() async throws {
        try await withFixture { fixture in
            let (name, machine) = try await fixture.machine(.virtualMachine)
            let member = try await fixture.builder.createUser(username: "mia", email: "mia@example.com")
            try await fixture.builder.addUserToOrganization(user: member, organization: fixture.organization)
            try await fixture.group.addMember(member.requireID(), on: fixture.app.db)
            #expect(try await fixture.add(name).status == .noContent)
            try await fixture.policy("reads", .allow, ["vm:read"])

            let result = try await WhoCanService.whoCan(
                action: "vm:read", node: fixture.projectNode, app: fixture.app, on: fixture.app.db)
            let through = result.principals.filter { $0.via?.id == fixture.group.id }
            #expect(
                Set(through.map(\.principal)) == [
                    WhoCanPrincipalRef(type: .workload, id: machine.id),
                    WhoCanPrincipalRef(type: .user, id: try member.requireID()),
                ])
            #expect(through.allSatisfy { !$0.ceilinged && !$0.principalExternalToOrg })
        }
    }

    // MARK: - The endpoints

    @Test("Machines are listed by name and project, and adding one twice changes nothing")
    func listing() async throws {
        try await withFixture { fixture in
            var names: [Name] = []
            for kind in Self.kinds { names.append(try await fixture.machine(kind, named: kind.rawValue).name) }
            for _ in 1...2 {
                #expect(try await fixture.add(names[0], names[1], names[2], names[3]).status == .noContent)
            }
            let listed = try await fixture.listed()
            #expect(Set(listed.map { Name(type: $0.type, id: $0.id) }) == Set(names) && listed.count == 4)
            #expect(listed.allSatisfy { $0.name == $0.type.rawValue && $0.joinedAt != nil })
            #expect(listed.allSatisfy { ($0.project == nil) == ($0.type == .workload) })

            let groups = "/api/organizations/\(fixture.organization.id!)/groups"
            let group = try await fixture.send(.GET, "\(groups)/\(fixture.group.id!)").content
                .decode(GroupResponse.self)
            #expect(group.machineCount == 4 && group.memberCount == 0)
            let all = try await fixture.send(.GET, groups).content.decode([GroupResponse].self)
            #expect(all.map(\.machineCount) == [4])

            // Gone with the machine, or with the group.
            try await VM.query(on: fixture.app.db).filter(\.$id == names[0].id).delete()
            #expect(try await fixture.listed().count == 3)
            #expect(try await fixture.send(.DELETE, "\(groups)/\(fixture.group.id!)").status == .noContent)
            #expect(try await GroupMachine.query(on: fixture.app.db).count() == 0)
        }
    }

    @Test("Adding or removing a machine takes the permission to manage groups, for people and machines alike")
    func permission() async throws {
        try await withFixture { fixture in
            let (account, machine) = try await fixture.machine(.serviceAccount)
            let itself = try await fixture.token(of: .serviceAccount)
            let member = try await fixture.builder.createUser(username: "mia", email: "mia@example.com")
            try await fixture.builder.addUserToOrganization(user: member, organization: fixture.organization)
            let person = try await member.generateAPIKey(on: fixture.app.db)

            for token in [itself, person] {
                #expect(try await fixture.add(account, as: token).status == .forbidden)
                #expect(try await fixture.remove(account, as: token) == .forbidden)
                #expect(try await fixture.send(.GET, fixture.machines, as: token).status == .forbidden)
            }
            #expect(try await fixture.listed().isEmpty)

            // Being in the group gives no say over it, and neither does a role on
            // the project.
            #expect(try await fixture.add(account).status == .noContent)
            try await RoleBindingService.grant(
                principalType: .serviceAccount, principalID: machine.id, role: .admin, nodeType: .project,
                nodeID: fixture.project.requireID(), createdBy: nil, on: fixture.app.db)
            #expect(try await fixture.remove(account, as: itself) == .forbidden)

            try await RoleBindingService.grant(
                principalType: .serviceAccount, principalID: machine.id, role: .admin, nodeType: .organization,
                nodeID: fixture.organization.requireID(), createdBy: nil, on: fixture.app.db)
            #expect(try await fixture.remove(account, as: itself) == .noContent)
        }
    }

    @Test("Only machines of the group's own organization can be in it")
    func ownOrganization() async throws {
        try await withFixture { fixture in
            let other = try await fixture.builder.createOrganization(name: "Other")
            let theirs = try await fixture.builder.createProject(name: "Theirs", description: "", organization: other)
            let (mine, _) = try await fixture.machine(.virtualMachine)
            for kind in Self.kinds {
                let (foreign, _) = try await fixture.machine(kind, in: theirs, named: "theirs")
                let missing = Name(type: kind, id: UUID())
                // Nothing of a request with one wrong machine in it is kept, and
                // the answer is the same for one that doesn't exist.
                for wrong in [foreign, missing] {
                    let response = try await fixture.add(mine, wrong)
                    #expect(response.status == .badRequest)
                    #expect(response.body.string.contains("This organization has no \(kind.rawValue)"))
                }
            }
            #expect(try await fixture.listed().isEmpty)
            for type in [Name.Kind.user, .group] {
                #expect(try await fixture.add(Name(type: type, id: UUID())).status == .badRequest)
            }
            // A group of another organization isn't found under this one.
            let foreign = Group(name: "Theirs", description: "", organizationID: try other.requireID())
            try await foreign.save(on: fixture.app.db)
            let path = "/api/organizations/\(fixture.organization.id!)/groups/\(foreign.id!)/machines"
            #expect(try await fixture.add(mine, to: path).status == .notFound)
        }
    }

    @Test("A project that moves to another organization takes its machines out of their groups")
    func transfer() async throws {
        try await withFixture { fixture in
            let stays = try await fixture.builder.createProject(
                name: "Stays", description: "", organization: fixture.organization)
            let (remaining, _) = try await fixture.machine(.virtualMachine, in: stays, named: "stays")
            #expect(try await fixture.add(remaining).status == .noContent)
            for kind in Self.kinds where kind != .workload {
                #expect(try await fixture.add(fixture.machine(kind).name).status == .noContent)
            }
            let other = try await fixture.builder.createOrganization(name: "Other")
            try await fixture.app.db.transaction { db in
                try await RoleBinding.query(on: db).filter(\.$nodeID == fixture.project.requireID()).delete()
                try await ProjectTransferIAM.requireSafeMove(fixture.project, to: other.requireID(), on: db)
            }
            #expect(try await fixture.listed().map(\.id) == [remaining.id])
        }
    }

    // MARK: - Synced groups

    @Test("A group that an identity provider fills takes no machines")
    func synced() async throws {
        try await withFixture { fixture in
            let (vm, _) = try await fixture.machine(.virtualMachine)
            let scim = Group(
                name: "SCIM", description: "", organizationID: fixture.organization.id!, scimProvisioned: true)
            try await scim.save(on: fixture.app.db)
            let groups = "/api/organizations/\(fixture.organization.id!)/groups"
            let refused = try await fixture.add(vm, to: "\(groups)/\(scim.id!)/machines")
            #expect(refused.status == .conflict && refused.body.string.contains("synced over SCIM"))

            let providers = "/api/organizations/\(fixture.organization.id!)/oidc-providers"
            var body: [String: Any] = [
                "name": "Okta", "clientID": "id", "clientSecret": "secret",
                "authorizationEndpoint": "https://idp.example.com/authorize",
                "tokenEndpoint": "https://idp.example.com/token", "jwksURI": "https://idp.example.com/jwks",
                "groupsClaim": "groups",
                "groupMappings": [["claimValue": "night", "groupID": fixture.group.id!.uuidString]],
            ]
            #expect(try await fixture.add(vm).status == .noContent)
            let mapped = try await fixture.send(.POST, providers, body)
            #expect(mapped.status == .conflict && mapped.body.string.contains("Night Shift"))

            #expect(try await fixture.remove(vm) == .noContent)
            let created = try await fixture.send(.POST, providers, body)
            #expect(created.status == .ok, "\(created.body.string)")
            let mine = try await fixture.add(vm)
            #expect(mine.status == .conflict && mine.body.string.contains("'Okta'"))

            // Without a claim to read, sign-in fills nothing. Giving it one is
            // refused again once there is a machine.
            let provider = try created.content.decode(OIDCProviderResponse.self)
            let path = "\(providers)/\(try #require(provider.id))"
            #expect(try await fixture.send(.PUT, path, ["groupsClaim": ""]).status == .ok)
            #expect(try await fixture.add(vm).status == .noContent)
            body = ["groupsClaim": "groups"]
            #expect(try await fixture.send(.PUT, path, body).status == .conflict)
        }
    }
}
