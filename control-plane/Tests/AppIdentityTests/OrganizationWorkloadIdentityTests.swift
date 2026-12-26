import Fluent
import Foundation
import StratoShared
import Testing
import Vapor
import VaporTesting

import AppTestSupport
@testable import App

/// The list behind the Workload Identity page: who is on it, in which order, and
/// who may see it.
@Suite("An organization's workload identities", .serialized, .postgresFixture)
struct OrganizationWorkloadIdentityTests {
    private typealias Page = OrganizationWorkloadIdentityController.IdentityListResponse
    private typealias Identity = OrganizationWorkloadIdentityController.Identity

    private struct Fixture {
        let app: Application
        let builder: TestDataBuilder
        let organization: Organization
        let web: Project
        /// Inside a folder.
        let data: Project
        let admin: String

        var organizationID: UUID { get throws { try organization.requireID() } }

        func registeredVM(_ name: String, in project: Project) async throws -> (vm: VM, principal: UUID) {
            let vm = try await builder.createVM(name: name, project: project)
            let row = try await GuestIdentity.register(
                vmID: vm.requireID(), organizationID: organizationID, createdBy: nil, on: app.db)
            return (vm, try row.requireID())
        }

        func registeredSandbox(_ name: String, in project: Project) async throws -> UUID {
            let sandbox = try await builder.createSandbox(name: name, project: project)
            return try await GuestIdentity.register(
                sandboxID: sandbox.requireID(), organizationID: organizationID, createdBy: nil,
                configuration: app.controlPlaneConfiguration, on: app.db
            ).requireID()
        }

        func serviceAccount(_ name: String, in project: Project, spiffeID: String? = nil) async throws -> UUID {
            let account = ServiceAccount(name: name, projectID: try project.requireID())
            try await account.save(on: app.db)
            if let spiffeID {
                try await WorkloadRegistration(
                    spiffeID: spiffeID, kind: .serviceAccount, serviceAccountID: account.requireID()
                ).save(on: app.db)
            }
            return try account.requireID()
        }

        func grant(
            _ role: IAMRole, to principal: UUID, _ type: IAMPrincipalType, on project: Project,
            expiresAt: Date? = nil
        ) async throws {
            try await RoleBindingService.grant(
                principalType: type, principalID: principal, role: role, nodeType: .project,
                nodeID: project.requireID(), createdBy: nil, expiresAt: expiresAt, on: app.db)
        }

        func turnOnCertificate(_ principal: UUID, trustDomain: String) async throws {
            let row = try #require(try await WorkloadRegistration.find(principal, on: app.db))
            try await row.setCertificateIssuance(inTrustDomain: trustDomain, on: app.db)
        }

        func get<Answer: Decodable>(
            _ path: String, as: Answer.Type = Answer.self, token: String? = nil
        ) async throws -> Answer {
            var answer: Answer?
            try await app.test(.GET, path) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token ?? admin)
            } afterResponse: { res in
                #expect(res.status == .ok, "\(path): \(res.body.string)")
                answer = try res.content.decode(Answer.self)
            }
            return try #require(answer)
        }

        func status(_ path: String, token: String) async throws -> HTTPStatus {
            var status = HTTPStatus.imATeapot
            try await app.test(.GET, path) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                status = res.status
            }
            return status
        }

        func identities(_ query: String = "") async throws -> Page {
            try await get("/api/organizations/\(organizationID)/workload-identities\(query)")
        }
    }

    private func withFixture(_ test: (Fixture) async throws -> Void) async throws {
        try await withTestApp { app in
            let builder = TestDataBuilder(db: app.db)
            let organization = try await builder.createOrganization(name: "Northwind")
            let admin = try await builder.createUser(username: "wi-admin", email: "wi-admin@example.com")
            try await builder.addUserToOrganization(user: admin, organization: organization, role: "admin")
            let folder = try await builder.createOU(name: "Data", description: "", organization: organization)
            try await test(
                Fixture(
                    app: app, builder: builder, organization: organization,
                    web: try await builder.createProject(name: "web", description: "", organization: organization),
                    data: try await builder.createProject(name: "data", description: "", ou: folder),
                    admin: try await admin.generateAPIKey(on: app.db)))
        }
    }

    @Test("Identities with access come first, and idle VMs and sandboxes are only counted")
    func groupsAndOrder() async throws {
        try await withFixture { f in
            let deployer = try await f.serviceAccount(
                "ci-deployer", in: f.web, spiffeID: "spiffe://ci.example/deployer")
            try await f.grant(.editor, to: deployer, .serviceAccount, on: f.web)
            _ = try await f.serviceAccount("abandoned", in: f.web)
            let metrics = try await f.registeredVM("Metrics", in: f.data)
            try await f.grant(.viewer, to: metrics.principal, .workload, on: f.web)
            try await f.grant(.operator, to: metrics.principal, .workload, on: f.data)
            let agent = try await f.registeredSandbox("agent-7f", in: f.web)
            try await f.turnOnCertificate(agent, trustDomain: "org-x.strato.local")
            // A role that has run out is no access.
            let idle = try await f.registeredVM("idle", in: f.web)
            try await f.grant(
                .admin, to: idle.principal, .workload, on: f.web, expiresAt: Date().addingTimeInterval(-60))
            try await WorkloadRegistration(
                spiffeID: "spiffe://partner.example/sync", kind: .workload, organizationID: f.organizationID,
                displayName: "inventory-sync"
            ).save(on: f.app.db)
            // A VM whose identity was revoked has none to list.
            _ = try await f.builder.createVM(name: "revoked", project: f.web)

            let page = try await f.identities()
            #expect(page.items.map(\.name) == ["ci-deployer", "Metrics", "agent-7f", "abandoned", "inventory-sync"])
            #expect(page.items.map(\.group) == [.access, .access, .certificate, .unused, .unused])
            #expect(page.items.map(\.kind) == [.serviceAccount, .vm, .sandbox, .serviceAccount, .workload])
            #expect(page.total == 5)
            #expect(page.counts == .init(access: 2, certificate: 1, unused: 2, idle: 1))

            let account = page.items[0]
            #expect(account.id == deployer)
            #expect(account.projectName == "web")
            #expect(account.spiffeIds.map(\.spiffeId) == ["spiffe://ci.example/deployer"])
            #expect(page.items[3].spiffeIds.isEmpty)

            let vm = page.items[1]
            #expect(vm.id == metrics.principal)
            #expect(vm.resourceId == metrics.vm.id)
            #expect(vm.projectName == "data")
            #expect(vm.roles.map(\.nodeName) == ["data", "web"])
            #expect(vm.roles.map(\.roleId) == [IAMRole.operator.seededID, IAMRole.viewer.seededID])
            #expect(vm.certificateSpiffeId == nil)

            let all = try await f.identities("?includeIdle=true&limit=1&offset=5")
            #expect(all.items.map(\.name) == ["idle"])
            #expect(all.items.first?.roles.isEmpty == true)
            #expect(all.total == 6)
            #expect(try await f.identities("?id=\(idle.principal)").items.map(\.name) == ["idle"])
        }
    }

    @Test("Filters narrow the list and its counts")
    func filters() async throws {
        try await withFixture { f in
            let metrics = try await f.registeredVM("metrics", in: f.data)
            try await f.grant(.viewer, to: metrics.principal, .workload, on: f.web)
            _ = try await f.registeredVM("web-1", in: f.web)
            let backup = try await f.serviceAccount(
                "backup", in: f.data, spiffeID: "spiffe://ci.example/nightly")
            try await f.grant(.operator, to: backup, .serviceAccount, on: f.data)

            #expect(try await f.identities("?kind=service_account").items.map(\.name) == ["backup"])
            #expect(try await f.identities("?search=NIGHT").items.map(\.name) == ["backup"])
            #expect(try await f.identities("?search=100%25").items.isEmpty)

            // The project's own identities, and those from elsewhere with a role on it.
            let web = try await f.identities("?projectId=\(f.web.requireID())&includeIdle=true")
            #expect(web.items.map(\.name) == ["metrics", "web-1"])
            #expect(web.counts == .init(access: 1, idle: 1))

            let path = "/api/organizations/\(try f.organizationID)/workload-identities"
            #expect(try await f.status(path + "?kind=agent", token: f.admin) == .badRequest)
            #expect(try await f.status(path + "?projectId=web", token: f.admin) == .badRequest)
        }
    }

    @Test("Only people who can read the organization's policies see the list, and only their own organization's")
    func authorization() async throws {
        try await withFixture { f in
            let member = try await f.builder.createUser(username: "wi-member", email: "wi-member@example.com")
            try await f.builder.addUserToOrganization(user: member, organization: f.organization, role: "member")
            // Admin of a project, but not of the organization.
            try await f.grant(.admin, to: member.requireID(), .user, on: f.web)
            let memberToken = try await member.generateAPIKey(on: f.app.db)

            let other = try await f.builder.createOrganization(name: "Contoso")
            let otherAdmin = try await f.builder.createUser(username: "wi-other", email: "wi-other@example.com")
            try await f.builder.addUserToOrganization(user: otherAdmin, organization: other, role: "admin")
            let otherToken = try await otherAdmin.generateAPIKey(on: f.app.db)
            _ = try await f.registeredVM("web-1", in: f.web)

            let path = "/api/organizations/\(try f.organizationID)/workload-identities"
            for token in [memberToken, otherToken] {
                #expect(try await f.status(path, token: token) == .forbidden)
                #expect(try await f.status(path + "/issuer", token: token) == .forbidden)
            }
            #expect(try await f.status("/api/workload-identity/hosts", token: f.admin) == .forbidden)

            let otherPage: Page = try await f.get(
                "/api/organizations/\(other.requireID())/workload-identities?includeIdle=true", token: otherToken)
            #expect(otherPage.items.isEmpty)
            #expect(otherPage.counts == .init())
        }
    }

    @Test("A VM is listed by where its project is now, and what it holds elsewhere stays unnamed")
    func movedProject() async throws {
        try await withFixture { f in
            let vm = try await f.registeredVM("moved", in: f.web)
            try await f.turnOnCertificate(vm.principal, trustDomain: "org-old.strato.local")
            try await f.grant(.viewer, to: vm.principal, .workload, on: f.data)

            let other = try await f.builder.createOrganization(name: "Contoso")
            let otherAdmin = try await f.builder.createUser(username: "wi-other", email: "wi-other@example.com")
            try await f.builder.addUserToOrganization(user: otherAdmin, organization: other, role: "admin")
            f.web.$organization.id = try other.requireID()
            try await f.web.save(on: f.app.db)

            #expect(try await f.identities("?includeIdle=true").items.isEmpty)
            let page: Page = try await f.get(
                "/api/organizations/\(other.requireID())/workload-identities",
                token: otherAdmin.generateAPIKey(on: f.app.db))
            let item = try #require(page.items.first)
            #expect(item.name == "moved")
            #expect(item.certificateNameOutdated)
            #expect(item.roles.count == 1)
            #expect(item.roles.first?.nodeId == nil)
            #expect(item.roles.first?.nodeName == nil)

            // Its registration still names the old organization, but the new one
            // is who gives it roles now.
            let path = "/api/projects/\(try f.web.requireID())/workload-grants/\(vm.principal)"
            let otherToken = try await otherAdmin.generateAPIKey(on: f.app.db)
            try await f.app.test(.PUT, path) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: otherToken)
                try req.content.encode(["role": "viewer"])
            } afterResponse: { res in
                #expect(res.status == .ok, "\(res.body.string)")
            }
            let oldPath = "/api/projects/\(try f.data.requireID())/workload-grants/\(vm.principal)"
            try await f.app.test(.PUT, oldPath) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: f.admin)
                try req.content.encode(["role": "editor"])
            } afterResponse: { res in
                #expect(res.status == .badRequest)
            }
        }
    }

    @Test("A policy that names an identity counts as access, and one that names nobody is pointed out")
    func policies() async throws {
        try await withFixture { f in
            let named = try await f.registeredVM("named", in: f.web)
            _ = try await f.registeredVM("plain", in: f.web)
            let organization = "Organization::\"\(try f.organizationID.uuidString.lowercased())\""
            func policy(_ name: String, principal: String, effect: IAMPolicyEffect = .permit, enabled: Bool = true)
                async throws
            {
                try await IAMPolicy(
                    name: name, ownerType: .organization, ownerID: f.organizationID,
                    cedarText: "\(effect.rawValue)(\(principal), action, resource in \(organization));",
                    effect: effect, enabled: enabled
                ).save(on: f.app.db)
            }
            try await policy(
                "named-vm", principal: "principal == Workload::\"\(named.principal.uuidString.lowercased())\"")
            try await policy("anyone", principal: "principal")
            try await policy("machines", principal: "principal is Workload")
            try await policy("people", principal: "principal is User")
            try await policy("team", principal: "principal in Group::\"\(UUID().uuidString.lowercased())\"")
            try await policy("off", principal: "principal", enabled: false)
            try await policy("ceiling", principal: "principal", effect: .forbid)

            let page = try await f.identities()
            #expect(page.items.map(\.name) == ["named"])
            #expect(page.items.first?.group == .access)
            #expect(page.items.first?.policies.map(\.name) == ["named-vm"])
            #expect(page.counts.idle == 1)
            #expect(page.openPolicies == ["anyone", "machines"])

            // Another organization's policy counts, but isn't named, and one that
            // lets everyone in there isn't mentioned.
            let other = try await f.builder.createOrganization(name: "Contoso")
            let otherID = try other.requireID()
            for (name, principal) in [
                ("theirs", "principal == Workload::\"\(named.principal.uuidString.lowercased())\""),
                ("their-door", "principal"),
            ] {
                try await IAMPolicy(
                    name: name, ownerType: .organization, ownerID: otherID,
                    cedarText:
                        "permit(\(principal), action, resource in Organization::\"\(otherID.uuidString.lowercased())\");",
                    effect: .permit, enabled: true
                ).save(on: f.app.db)
            }
            let again = try await f.identities()
            #expect(again.items.first?.policies.map(\.name) == ["named-vm", nil])
            #expect(again.items.first?.policies.last?.id == nil)
            #expect(again.openPolicies == ["anyone", "machines"])
        }
    }

    @Test("A guardrail that hides who has access to a project hides it here too")
    func hiddenProject() async throws {
        try await withFixture { f in
            let dataID = try f.data.requireID()
            let vm = try await f.registeredVM("runner", in: f.web)
            try await f.grant(.viewer, to: vm.principal, .workload, on: f.web)
            try await f.grant(.editor, to: vm.principal, .workload, on: f.data)
            for (name, principal) in [
                ("runner-only", "principal == Workload::\"\(vm.principal.uuidString.lowercased())\""),
                ("anyone", "principal"),
            ] {
                try await IAMPolicy(
                    name: name, ownerType: .project, ownerID: dataID,
                    cedarText:
                        "permit(\(principal), action, resource in Project::\"\(dataID.uuidString.lowercased())\");",
                    effect: .permit, enabled: true
                ).save(on: f.app.db)
            }
            let before = try #require(try await f.identities().items.first)
            #expect(before.roles.map(\.nodeName) == ["data", "web"])
            #expect(before.policies.map(\.name) == ["runner-only"])

            _ = try await GuardrailStore.create(
                name: "data-access-is-private", description: nil, effect: nil,
                node: IAMNode(type: .project, id: dataID), actions: ["iam:readPolicy"],
                principalMatch: .any, resourceMatch: .any, createdBy: nil, on: f.app.db)
            let version = try await PolicySetVersionService.current(on: f.app.db)
            await f.app.cedarPolicySet.rebuild(version: version, on: f.app.db)
            let page = try await f.identities()
            let after = try #require(page.items.first)
            #expect(after.roles.map(\.nodeName) == ["web", nil])
            #expect(after.roles.map(\.nodeId) == [try f.web.requireID(), nil])
            #expect(after.policies.map(\.name) == [nil])
            #expect(page.openPolicies.isEmpty)
            #expect(try await f.identities("?projectId=\(dataID)").items.isEmpty)
        }
    }

    @Test("The issuer is empty until the organization has a trust domain")
    func issuer() async throws {
        typealias Issuer = OrganizationWorkloadIdentityController.IssuerResponse
        try await withFixture { f in
            let path = "/api/organizations/\(try f.organizationID)/workload-identities/issuer"
            let before: Issuer = try await f.get(path)
            #expect(!before.available)
            #expect(before.trustDomain == nil)
            #expect(before.guests == 0)

            let domain = OrgTrustDomain()
            domain.organizationID = try f.organizationID
            domain.trustDomain = "org-x.strato.local"
            domain.phase = .active
            domain.bundlePEM = "a root"
            domain.bundleSequence = 1
            try await domain.save(on: f.app.db)
            try await f.turnOnCertificate(
                f.registeredVM("db-1", in: f.data).principal, trustDomain: "org-x.strato.local")
            try await f.turnOnCertificate(
                f.registeredSandbox("agent", in: f.web), trustDomain: "org-x.strato.local")

            let after: Issuer = try await f.get(path)
            #expect(after.trustDomain == "org-x.strato.local")
            #expect(after.bundlePem == "a root")
            #expect(after.guests == 2)
            #expect(try await f.identities().items.allSatisfy { !$0.certificateNameOutdated })
        }
    }

    @Test("Someone who can read the policies but not the guests learns nothing about the guests")
    func hiddenGuests() async throws {
        try await withFixture { f in
            for (name, project) in [("db-1", f.data), ("web-1", f.web)] {
                try await f.turnOnCertificate(
                    f.registeredVM(name, in: project).principal, trustDomain: "org-x.strato.local")
            }
            let auditor = try await f.builder.createUser(username: "wi-auditor", email: "wi-auditor@example.com")
            try await f.builder.addUserToOrganization(user: auditor, organization: f.organization, role: "member")
            let roleID = UUID()
            try await IAMRoleDefinition(
                id: roleID, name: "auditor", ownerType: .organization, ownerID: f.organizationID,
                cedarText: RoleDescriptor.canonicalPermitText(id: roleID, actions: ["iam:readPolicy"]),
                actions: ["iam:readPolicy"], managed: false
            ).save(on: f.app.db)
            try await PolicySetVersionService.bump(reason: "test auditor role", on: f.app.db)
            await f.app.announcePolicySetChange()
            try await RoleBindingService.grant(
                principalType: .user, principalID: auditor.requireID(), roleID: roleID,
                nodeType: .organization, nodeID: f.organizationID, createdBy: nil, on: f.app.db)
            try await f.grant(.viewer, to: auditor.requireID(), .user, on: f.web)

            let token = try await auditor.generateAPIKey(on: f.app.db)
            let path = "/api/organizations/\(try f.organizationID)/workload-identities"
            let page: Page = try await f.get(path, token: token)
            #expect(page.items.map(\.name) == ["web-1"])
            #expect(page.counts.certificate == 1)
            let issuer: OrganizationWorkloadIdentityController.IssuerResponse = try await f.get(
                path + "/issuer", token: token)
            #expect(issuer.guests == 1)
        }
    }

    @Test("Hosts report how many guests have certificates and which of them are in trouble")
    func hosts() async throws {
        typealias Host = OrganizationWorkloadIdentityController.HostResponse
        try await withFixture { f in
            let system = try await f.builder.createUser(
                username: "wi-system", email: "wi-system@example.com", isSystemAdmin: true)
            let token = try await system.generateAPIKey(on: f.app.db)
            _ = try await f.builder.registerAgent(on: f.app, named: "host-1")
            let agent = try #require(try await Agent.query(on: f.app.db).filter(\.$name == "host-1").first())
            let agentID = try agent.requireID()
            for (name, certificate) in [("a", true), ("b", false)] {
                let vm = try await f.registeredVM(name, in: f.web)
                vm.vm.hypervisorId = agentID.uuidString
                try await vm.vm.save(on: f.app.db)
                if certificate { try await f.turnOnCertificate(vm.principal, trustDomain: "org-x.strato.local") }
            }

            func beat(_ health: GuestIdentityHealth?) async throws -> Host {
                let current = try #require(try await Agent.find(agentID, on: f.app.db))
                try await f.app.agentService.updateAgentHeartbeat(
                    AgentHeartbeatMessage(
                        agentId: agentID.uuidString, resources: current.resources, guestIdentityHealth: health),
                    fromAgentKey: current.identity.key)
                let hosts: [Host] = try await f.get("/api/workload-identity/hosts", token: token)
                return try #require(hosts.first { $0.id == agentID })
            }

            let quiet = try await beat(nil)
            #expect(quiet.guests == 2)
            #expect(quiet.certificates == 1)
            #expect(quiet.health == nil)

            var vms = GuestIdentityKindHealth()
            vms.refused = 1
            vms.failing = 1
            vms.channelsMissing = 1
            vms.issuing = 1
            var sandboxes = GuestIdentityKindHealth()
            sandboxes.expiring = 2
            let troubled = try #require(try await beat(GuestIdentityHealth(vms: vms, sandboxes: sandboxes)).health)
            #expect(troubled.refused == 1)
            #expect(troubled.expiring == 2)
            #expect(troubled.waiting == 1)
            #expect(troubled.disconnected == 1)
            // The VM's three problems can be one VM's.
            #expect(troubled.needingAttention == 3)

            // An agent that restarted has nothing to say until it looks again.
            #expect(try await beat(nil).health == nil)
        }
    }
}
