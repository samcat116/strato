import AppTestSupport
import Fluent
import StratoShared
import Testing
import Vapor
import VaporTesting

@testable import App

/// Labels and annotations on networks and what belongs to them, service
/// accounts, sites and agents (STR-467).
@Suite("Network Labels", .serialized, .postgresFixture)
struct NetworkLabelsTests {

    enum Kind: String, CaseIterable {
        case network, floatingIP, loadBalancer, securityGroup, dnsZone, dnsRecord, serviceAccount, site, agent
    }

    private struct Metadata: Content, Equatable {
        var labels: [String: String]
        var annotations: [String: String]
    }

    private struct Body: Content {
        var name: String?
        var labels: [String: String]?
        var annotations: [String: String]?
        // Creation only.
        var projectId: UUID?
        var subnet: String?
        var siteId: UUID?
        var poolId: UUID?
        var logicalNetworkId: UUID?
        var `protocol`: String?
        var type: String?
        var value: String?
        var organizationId: UUID?
    }

    private struct Fixture {
        let app: Application
        let organization: Organization
        let project: Project
        let pool: FloatingIPPool
        let network: LogicalNetwork
        let floatingIP: FloatingIP
        let loadBalancer: LoadBalancer
        let securityGroup: SecurityGroup
        let zone: DNSZone
        let record: DNSRecord
        let serviceAccount: ServiceAccount
        let site: Site
        let agentID: String
        let admin: String
        let editor: String
        let infrastructure: String

        /// A caller who may update this type but not its labels. Sites and
        /// agents are for admins, so there it takes a custom role.
        func labelless(_ kind: Kind) -> String {
            switch kind {
            case .site, .agent: infrastructure
            default: editor
            }
        }

        func method(_ kind: Kind) -> HTTPMethod {
            switch kind {
            case .serviceAccount, .agent: .PATCH
            default: .PUT
            }
        }

        func path(_ kind: Kind) throws -> String {
            switch kind {
            case .network: "/api/networks/\(try network.requireID())"
            case .floatingIP: "/api/floating-ips/\(try floatingIP.requireID())"
            case .loadBalancer: "/api/load-balancers/\(try loadBalancer.requireID())"
            case .securityGroup: "/api/security-groups/\(try securityGroup.requireID())"
            case .dnsZone: "/api/dns-zones/\(try zone.requireID())"
            case .dnsRecord: "/api/dns-zones/\(try zone.requireID())/records/\(try record.requireID())"
            case .serviceAccount: "/api/service-accounts/\(try serviceAccount.requireID())"
            case .site: "/api/sites/\(try site.requireID())"
            case .agent: "/api/agents/\(agentID)"
            }
        }

        func send(
            _ method: HTTPMethod, _ path: String, as token: String, _ body: Body? = nil
        ) async throws -> TestingHTTPResponse {
            var result: TestingHTTPResponse?
            try await app.test(method, path) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                if let body { try req.content.encode(body) }
            } afterResponse: { response in
                result = response
            }
            return try #require(result)
        }

        func update(_ kind: Kind, as token: String, _ body: Body) async throws -> TestingHTTPResponse {
            try await send(method(kind), path(kind), as: token, body)
        }

        /// What a later read returns, so it also covers what was stored.
        func read(_ kind: Kind) async throws -> Metadata {
            try await send(.GET, path(kind), as: admin).content.decode(Metadata.self)
        }
    }

    private func withFixture(_ test: (Fixture) async throws -> Void) async throws {
        try await withTestApp { app in
            let builder = TestDataBuilder(db: app.db)
            let organization = try await builder.createOrganization(name: "Network Labels Org")
            let organizationID = try organization.requireID()
            let project = try await builder.createProject(name: "Net", description: "d", organization: organization)
            let projectID = try project.requireID()

            let infrastructureID = UUID()
            let actions = ["site:read", "site:manage", "agent:read", "agent:manage"]
            try await IAMRoleDefinition(
                id: infrastructureID, name: "infrastructure", ownerType: .organization, ownerID: organizationID,
                cedarText: RoleDescriptor.canonicalPermitText(id: infrastructureID, actions: actions),
                actions: actions, managed: false
            ).save(on: app.db)
            try await PolicySetVersionService.bump(reason: "test infrastructure role", on: app.db)
            await app.announcePolicySetChange()

            var tokens: [String] = []
            for (name, role) in [
                ("admin", "admin"), ("editor", "editor"), ("infra", infrastructureID.uuidString),
            ] {
                let user = try await builder.createUser(username: "net-\(name)", email: "net-\(name)@example.com")
                try await builder.addUserToOrganization(user: user, organization: organization, role: role)
                user.currentOrganizationId = organizationID
                try await user.save(on: app.db)
                tokens.append(try await user.generateAPIKey(on: app.db))
            }

            let site = try await builder.placementSite(for: project)
            let siteID = try site.requireID()
            let agentID = try await builder.registerAgent(on: app, named: "labels-agent", siteID: siteID)
            site.$networkControllerAgent.id = try #require(UUID(uuidString: agentID))
            try await site.save(on: app.db)

            let network = try await builder.createNetwork(name: "net", project: project, site: site)
            let networkID = try network.requireID()
            let pool = FloatingIPPool(
                name: "public", cidr: "203.0.113.0/24", gateway: "203.0.113.1", siteID: siteID,
                organizationScope: .organization(organizationID))
            try await pool.save(on: app.db)
            let loadBalancer = LoadBalancer(
                name: "lb", projectID: projectID, logicalNetworkID: networkID, vip: "192.168.1.50",
                protocolName: .tcp)
            try await loadBalancer.save(on: app.db)
            let floatingIP = FloatingIP(
                poolID: try pool.requireID(), address: "203.0.113.10", projectID: projectID,
                loadBalancerID: try loadBalancer.requireID())
            try await floatingIP.save(on: app.db)
            let securityGroup = SecurityGroup(projectID: projectID, name: "web")
            try await securityGroup.save(on: app.db)
            let zone = DNSZone(name: "labels.internal", projectID: projectID)
            try await zone.save(on: app.db)
            try await DNSZoneNetwork(zoneID: zone.requireID(), logicalNetworkID: networkID).save(on: app.db)
            let record = DNSRecord(zoneID: try zone.requireID(), name: "www", type: .a, value: "192.0.2.10")
            try await record.save(on: app.db)
            let serviceAccount = ServiceAccount(name: "ci", projectID: projectID)
            try await serviceAccount.save(on: app.db)

            let fixture = Fixture(
                app: app, organization: organization, project: project, pool: pool, network: network,
                floatingIP: floatingIP, loadBalancer: loadBalancer, securityGroup: securityGroup, zone: zone,
                record: record, serviceAccount: serviceAccount, site: site, agentID: agentID,
                admin: tokens[0], editor: tokens[1], infrastructure: tokens[2])
            try await withLabelHistoryChecked(app) { try await test(fixture) }
        }
    }

    // MARK: - Updating

    @Test("An admin sets, keeps and clears labels and annotations", arguments: Kind.allCases)
    func setKeepAndClear(kind: Kind) async throws {
        try await withFixture { fixture in
            let expected = Metadata(labels: ["team": "web"], annotations: ["note": "new"])
            let set = try await fixture.update(
                kind, as: fixture.admin, Body(labels: expected.labels, annotations: expected.annotations))
            #expect(set.status == .ok, "\(set.body.string)")
            #expect(try set.content.decode(Metadata.self) == expected)
            #expect(try await fixture.read(kind) == expected)

            // Leaving a field out keeps it.
            _ = try await fixture.update(kind, as: fixture.admin, Body(annotations: ["note": "newer"]))
            #expect(try await fixture.read(kind) == Metadata(labels: ["team": "web"], annotations: ["note": "newer"]))
            _ = try await fixture.update(kind, as: fixture.admin, Body(labels: [:]))
            #expect(try await fixture.read(kind) == Metadata(labels: [:], annotations: ["note": "newer"]))
            _ = try await fixture.update(kind, as: fixture.admin, Body(annotations: [:]))
            #expect(try await fixture.read(kind) == Metadata(labels: [:], annotations: [:]))

            let invalid = try await fixture.update(kind, as: fixture.admin, Body(labels: ["": "x"]))
            #expect(invalid.status == .badRequest)
        }
    }

    @Test(
        "Updating a resource doesn't allow changing its labels, and a refused request saves nothing",
        arguments: Kind.allCases)
    func updaterCannotChangeLabels(kind: Kind) async throws {
        try await withFixture { fixture in
            let caller = fixture.labelless(kind)
            let before = Metadata(labels: ["team": "web"], annotations: ["note": "old"])
            _ = try await fixture.update(
                kind, as: fixture.admin, Body(labels: before.labels, annotations: before.annotations))
            for labels in [["team": "db"], ["team": "web", "tier": "prod"], [:]] {
                let refused = try await fixture.update(
                    kind, as: caller, Body(labels: labels, annotations: ["note": "refused"]))
                #expect(refused.status == .forbidden)
                #expect(refused.body.string.contains("label:manage"))
            }
            #expect(try await fixture.read(kind) == before)

            // Sending back the labels that are already there changes nothing.
            let accepted = try await fixture.update(
                kind, as: caller, Body(labels: before.labels, annotations: ["note": "mine"]))
            #expect(accepted.status == .ok, "\(accepted.body.string)")
            #expect(try await fixture.read(kind) == Metadata(labels: before.labels, annotations: ["note": "mine"]))
        }
    }

    @Test("No agent has to do anything after a label or annotation changed")
    func labelsLeaveDesiredStateAlone() async throws {
        try await withFixture { fixture in
            struct Desired: Equatable {
                var networks: [DesiredNetworkState]
                var generations: [Int64]
                var loadBalancer: LoadBalancerObservedState
            }
            fixture.loadBalancer.observedState = .active
            try await fixture.loadBalancer.save(on: fixture.app.db)

            func desired() async throws -> Desired {
                let db = fixture.app.db
                let network = try #require(await LogicalNetwork.find(fixture.network.id, on: db))
                let loadBalancer = try #require(await LoadBalancer.find(fixture.loadBalancer.id, on: db))
                let group = try #require(await SecurityGroup.find(fixture.securityGroup.id, on: db))
                let state = try await fixture.app.desiredStateAssembler.assemble(agentId: fixture.agentID)
                #expect(!state.networks.values.isEmpty)
                return Desired(
                    networks: state.networks.values,
                    generations: [network.generation, loadBalancer.generation, group.generation],
                    loadBalancer: loadBalancer.observedState)
            }

            // Any first update gives the fixture's network its resolver address,
            // which agents do realize.
            _ = try await fixture.update(.network, as: fixture.admin, Body())
            let before = try await desired()
            for kind in Kind.allCases where kind != .site && kind != .agent {
                let changed = try await fixture.update(
                    kind, as: fixture.admin, Body(labels: ["team": "web"], annotations: ["note": "new"]))
                #expect(changed.status == .ok)
                let after = try await desired()
                #expect(after.loadBalancer == before.loadBalancer, "\(kind)")
                #expect(after.generations == before.generations, "\(kind)")
                #expect(after.networks == before.networks, "\(kind)")
            }
        }
    }

    @Test("Agents aren't woken for a label or annotation, only for what they realize", arguments: Kind.allCases)
    func labelsRingNoAgent(kind: Kind) async throws {
        try await withFixture { fixture in
            let registry = fixture.app.desiredStatePollRegistry
            // The first update settles what the fixture left out.
            _ = try await fixture.update(kind, as: fixture.admin, Body())
            let before = await registry.ringCount
            let changed = try await fixture.update(
                kind, as: fixture.admin, Body(labels: ["team": "web"], annotations: ["note": "new"]))
            #expect(changed.status == .ok)
            #expect(await registry.ringCount == before)

            if kind == .network {
                _ = try await fixture.update(kind, as: fixture.admin, Body(name: "renamed"))
                #expect(await registry.ringCount > before)
            }
        }
    }

    // MARK: - Finding

    @Test("Every list finds resources by their labels and annotations", arguments: Kind.allCases)
    func listsAreFiltered(kind: Kind) async throws {
        try await withFixture { fixture in
            _ = try await fixture.update(
                kind, as: fixture.admin, Body(labels: metadataFilterLabels, annotations: metadataFilterAnnotations))
            let item = try fixture.path(kind)
            let id = try #require(item.split(separator: "/").last.flatMap { UUID(uuidString: String($0)) })
            let list =
                kind == .serviceAccount
                ? "/api/projects/\(try fixture.project.requireID())/service-accounts"
                : item.split(separator: "/").dropLast().map { "/\($0)" }.joined()
            try await expectMetadataFilters(fixture.app, list: list, find: id, as: fixture.admin)
        }
    }

    // MARK: - Creating

    /// Agents enroll by themselves, and their labels are set afterwards.
    @Test(
        "Setting labels on something new takes the label permission",
        arguments: Kind.allCases.filter { $0 != .agent })
    func createWithLabels(kind: Kind) async throws {
        try await withFixture { fixture in
            let projectID = try fixture.project.requireID()
            var body = Body(name: "created", labels: ["team": "web"], annotations: ["note": "new"])
            body.projectId = projectID
            let path: String
            switch kind {
            case .network:
                path = "/api/networks"
                body.subnet = "10.20.0.0/24"
                body.siteId = try fixture.site.requireID()
            case .floatingIP:
                path = "/api/floating-ips"
                body.poolId = try fixture.pool.requireID()
            case .loadBalancer:
                path = "/api/load-balancers"
                body.logicalNetworkId = try fixture.network.requireID()
                body.protocol = "tcp"
            case .securityGroup: path = "/api/security-groups"
            case .dnsZone:
                path = "/api/dns-zones"
                body.name = "created.internal"
            case .dnsRecord:
                path = "\(try fixture.path(.dnsZone))/records"
                body.type = "A"
                body.value = "192.0.2.20"
            case .serviceAccount: path = "/api/projects/\(projectID)/service-accounts"
            case .site, .agent:
                path = "/api/sites"
                body.organizationId = try fixture.organization.requireID()
            }

            let refused = try await fixture.send(.POST, path, as: fixture.labelless(kind), body)
            #expect(refused.status == .forbidden)
            #expect(refused.body.string.contains("label:manage"), "\(refused.body.string)")

            let created = try await fixture.send(.POST, path, as: fixture.admin, body)
            #expect([.ok, .created].contains(created.status), "\(created.body.string)")
            #expect(
                try created.content.decode(Metadata.self)
                    == Metadata(labels: ["team": "web"], annotations: ["note": "new"]))
        }
    }
}
