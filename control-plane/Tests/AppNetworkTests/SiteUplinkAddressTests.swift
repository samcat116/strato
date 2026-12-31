import AppTestSupport
import Fluent
import SQLKit
import StratoShared
import Testing
import Vapor
import VaporTesting

@testable import App

/// An uplink address of its own for each project's router at a site (STR-425).
@Suite("Site uplink addresses", .serialized, .postgresFixture)
struct SiteUplinkAddressTests {
    private struct Fixture {
        let app: Application
        let organization: Organization
        let projects: [Project]
        let site: Site
        let token: String
        let memberToken: String

        func send<Body: Content>(
            _ method: HTTPMethod, _ path: String, token: String? = nil, body: Body?
        ) async throws -> TestingHTTPResponse {
            var response: TestingHTTPResponse?
            try await app.test(method, path) { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token ?? self.token)
                if let body { try req.content.encode(body) }
            } afterResponse: {
                response = $0
            }
            return try #require(response)
        }

        var path: String { get throws { "/api/sites/\(try site.requireID())/uplink-addresses" } }

        func setRange(_ cidr: String?, _ cidr6: String? = nil, token: String? = nil) async throws
            -> TestingHTTPResponse
        {
            try await send(
                .PUT, path, token: token, body: UpdateSiteUplinkAddressesRequest(cidr: cidr, cidr6: cidr6))
        }

        func current() async throws -> SiteUplinkAddressesResponse {
            try await SiteUplinkAddressService.response(for: site.requireID(), on: app.db)
        }

        func addresses() async throws -> [String: String] {
            Dictionary(uniqueKeysWithValues: try await current().addresses.map { ($0.projectName, $0.address) })
        }

        func createNetwork(
            _ name: String, _ octet: Int, project: Int, externalAccess: Bool = true
        ) async throws -> TestingHTTPResponse {
            struct Body: Content {
                let name: String
                let subnet: String
                let projectId: UUID
                let siteId: UUID
                let externalAccess: Bool
            }
            return try await send(
                .POST, "/api/networks",
                body: Body(
                    name: name, subnet: "10.\(octet).0.0/24", projectId: projects[project].requireID(),
                    siteId: site.requireID(), externalAccess: externalAccess))
        }
    }

    private struct ErrorBody: Content { let reason: String }

    private func withFixture(
        maxConnectionsPerEventLoop: Int = 2, _ test: (Fixture) async throws -> Void
    ) async throws {
        try await withTestApp(maxConnectionsPerEventLoop: maxConnectionsPerEventLoop) { app in
            let builder = TestDataBuilder(db: app.db)
            let admin = try await builder.createUser(
                username: "uplink-admin", email: "uplink@example.com", isSystemAdmin: true)
            let member = try await builder.createUser(username: "uplink-member", email: "member@example.com")
            let organization = try await builder.createOrganization(name: "Uplink")
            try await builder.addUserToOrganization(user: member, organization: organization, role: "member")
            var projects: [Project] = []
            for name in ["A", "B", "C"] {
                projects.append(
                    try await builder.createProject(name: name, description: "", organization: organization))
            }
            let site = try await builder.createSite(
                name: "Uplink site", organizationScope: .organization(organization.requireID()))
            try await test(
                Fixture(
                    app: app, organization: organization, projects: projects, site: site,
                    token: try await admin.generateAPIKey(on: app.db),
                    memberToken: try await member.generateAPIKey(on: app.db)))
        }
    }

    @Test("Without a range nothing is assigned, and a second project is warned about")
    func noRange() async throws {
        try await withFixture { fixture in
            #expect(try await fixture.current().warning == nil)
            let first = try await fixture.createNetwork("a", 1, project: 0).content.decode(NetworkResponse.self)
            #expect(first.uplinkAddress == nil && first.uplinkWarning == nil)
            let sibling = try await fixture.createNetwork("a2", 2, project: 0).content.decode(NetworkResponse.self)
            #expect(sibling.uplinkWarning == nil)
            let isolated = try await fixture.createNetwork("b-internal", 3, project: 1, externalAccess: false)
                .content.decode(NetworkResponse.self)
            #expect(isolated.uplinkWarning == nil)
            // Nothing is wrong for the project yet, but the site's managers are told.
            #expect(try await fixture.current().warning == SiteUplinkAddressService.singleProjectWarning)

            let second = try await fixture.createNetwork("b", 4, project: 1).content.decode(NetworkResponse.self)
            #expect(second.uplinkWarning == SiteUplinkAddressService.sharedAddressWarning)
            #expect(try await fixture.current().warning == SiteUplinkAddressService.sharedAddressWarning)
            #expect(try await fixture.current().addresses.isEmpty)
        }
    }

    @Test("A network without IPv4 is warned about at a site that has no IPv6 uplink")
    func ipv6OnlyWithoutUplink() async throws {
        try await withFixture { fixture in
            let created = try await fixture.send(
                .POST, "/api/networks",
                body: CreateNetworkRequest(
                    name: "six", projectId: fixture.projects[0].requireID(), siteId: fixture.site.requireID())
            ).content.decode(NetworkResponse.self)
            // Until the site has settings, only its hosts know.
            #expect(created.uplinkWarning == nil)
            func warning() async throws -> String? {
                try await fixture.send(.GET, "/api/networks/\(#require(created.id))", body: String?.none)
                    .content.decode(NetworkResponse.self).uplinkWarning
            }
            let site = try #require(try await Site.find(fixture.site.requireID(), on: fixture.app.db))
            site.uplinkType = .lan
            site.uplinkGateway = "192.0.2.1/24"
            try await site.save(on: fixture.app.db)
            #expect(try await warning() == SiteUplinkAddressService.noIPv6Warning)
            #expect(created.nat64 == .off)
            site.nat64 = .gateway
            try await site.save(on: fixture.app.db)
            #expect(try await warning() == nil)
            site.nat64 = .off
            site.uplinkGateway6 = "2001:db8::1/64"
            try await site.save(on: fixture.app.db)
            #expect(try await warning() == nil)
        }
    }

    @Test("Each project with external access gets one address, kept until its last such network goes")
    func followsNetworks() async throws {
        try await withFixture { fixture in
            #expect(try await fixture.setRange("192.0.2.18/28", "2001:db8::40/122").status == .ok)
            let range = try await fixture.current()
            #expect(range.cidr == "192.0.2.16/28" && range.cidr6 == "2001:db8::40/122")

            let a = try await fixture.createNetwork("a", 1, project: 0).content.decode(NetworkResponse.self)
            #expect(a.uplinkAddress == "192.0.2.17" && a.uplinkAddress6 == "2001:db8::41")
            let a2 = try await fixture.createNetwork("a2", 2, project: 0).content.decode(NetworkResponse.self)
            #expect(a2.uplinkAddress == a.uplinkAddress)
            let internalB = try await fixture.createNetwork("b", 3, project: 1, externalAccess: false)
                .content.decode(NetworkResponse.self)
            #expect(internalB.uplinkAddress == nil)

            // Turning external access on assigns, and the assignment survives
            // the loss of a sibling network.
            let opened = try await fixture.send(
                .PUT, "/api/networks/\(#require(internalB.id))", body: ["externalAccess": true])
            #expect(try opened.content.decode(NetworkResponse.self).uplinkAddress == "192.0.2.18")
            #expect(
                try await fixture.send(.DELETE, "/api/networks/\(#require(a.id))", body: String?.none).status
                    == .noContent)
            #expect(try await fixture.addresses() == ["A": "192.0.2.17", "B": "192.0.2.18"])

            #expect(
                try await fixture.send(.DELETE, "/api/networks/\(#require(a2.id))", body: String?.none).status
                    == .noContent)
            #expect(try await fixture.addresses() == ["B": "192.0.2.18"])
            let closed = try await fixture.send(
                .PUT, "/api/networks/\(#require(internalB.id))", body: ["externalAccess": false])
            #expect(try closed.content.decode(NetworkResponse.self).uplinkAddress == nil)
            #expect(try await fixture.addresses().isEmpty)
        }
    }

    @Test("Changing the range keeps addresses that still fit and gives networks a new generation")
    func changingRange() async throws {
        try await withFixture { fixture in
            for index in 0..<3 {
                #expect(try await fixture.createNetwork("n\(index)", index + 1, project: index).status == .ok)
            }
            func generations() async throws -> [Int64] {
                try await LogicalNetwork.query(on: fixture.app.db).sort(\.$name).all().map(\.generation)
            }
            let before = try await generations()
            #expect(try await fixture.setRange("192.0.2.0/29").status == .ok)
            #expect(try await generations() == before.map { $0 + 1 })
            #expect(Set(try await fixture.addresses().values) == ["192.0.2.1", "192.0.2.2", "192.0.2.3"])
            let assigned = try await fixture.addresses()

            #expect(try await fixture.setRange("192.0.2.0/28", "2001:db8::/120").status == .ok)
            #expect(try await fixture.addresses() == assigned)
            #expect(try await fixture.current().addresses.allSatisfy { $0.address6 != nil })

            // Too small for three projects: refused as a whole.
            let refused = try await fixture.setRange("192.0.2.0/30")
            #expect(refused.status == .conflict)
            #expect(try await fixture.current().cidr == "192.0.2.0/28")
            #expect(try await fixture.addresses() == assigned)

            #expect(try await fixture.setRange(nil).status == .ok)
            #expect(try await fixture.addresses().isEmpty)
        }
    }

    @Test("An address that still fits is not given to another project when IPv6 is added")
    func addingIPv6KeepsAddresses() async throws {
        try await withFixture { fixture in
            #expect(try await fixture.setRange("192.0.2.0/28").status == .ok)
            // Projects are assigned addresses in this order, so the first one
            // would take the address of the second.
            let order = try fixture.projects.indices.sorted {
                try fixture.projects[$0].requireID().uuidString < fixture.projects[$1].requireID().uuidString
            }
            let (first, second) = (order[0], order[1])
            #expect(try await fixture.createNetwork("first", 1, project: first).status == .ok)
            #expect(try await fixture.createNetwork("second", 2, project: second).status == .ok)
            let row = try #require(
                try await SiteUplinkAddress.query(on: fixture.app.db)
                    .filter(\.$project.$id == fixture.projects[second].requireID()).first())
            row.address = "192.0.2.9"
            try await row.save(on: fixture.app.db)

            #expect(try await fixture.setRange("192.0.2.8/29", "2001:db8::/120").status == .ok)
            #expect(
                try await fixture.addresses() == [
                    fixture.projects[first].name: "192.0.2.10", fixture.projects[second].name: "192.0.2.9",
                ])
        }
    }

    @Test("A network created while a range change waits gets a new generation too")
    func rangeChangeSeesConcurrentNetwork() async throws {
        // The transaction stays open while the request and the check for it run.
        try await withFixture(maxConnectionsPerEventLoop: 8) { fixture in
            #expect(try await fixture.setRange("192.0.2.16/28").status == .ok)
            let siteID = try fixture.site.requireID()
            let sql = try #require(fixture.app.db as? any SQLDatabase)
            let (created, request) = try await fixture.app.db.transaction { db in
                // What creating a network does, held open before its commit.
                let network = try await TestDataBuilder(db: db).createNetwork(
                    name: "raced", project: fixture.projects[0], site: fixture.site)
                try await SiteUplinkAddressService.refresh(siteID: siteID, on: db)
                // This holds the site's lock now, so the request lists the
                // site's networks without the new one, then waits.
                let request = Task { try await fixture.setRange("192.0.2.32/28") }
                for _ in 0..<200 {
                    let waiting = try await sql.raw(
                        """
                        SELECT COUNT(*) AS count FROM pg_stat_activity
                        WHERE datname = current_database() AND wait_event_type = 'Lock'
                          AND query ILIKE '%advisory%'
                        """
                    ).first(decodingColumn: "count", as: Int.self)
                    if waiting ?? 0 > 0 { return (network, request) }
                    try await Task.sleep(for: .milliseconds(50))
                }
                Issue.record("The request never waited for the site's lock")
                return (network, request)
            }
            #expect(try await request.value.status == .ok)
            #expect(try await fixture.addresses() == ["A": "192.0.2.33"])
            let stored = try #require(try await LogicalNetwork.find(created.requireID(), on: fixture.app.db))
            #expect(stored.generation == created.generation + 1)
        }
    }

    @Test("A project that finds no free address is refused, with the reason")
    func exhausted() async throws {
        try await withFixture { fixture in
            #expect(try await fixture.setRange("192.0.2.0/30").status == .ok)
            for index in 0..<2 {
                #expect(try await fixture.createNetwork("n\(index)", index + 1, project: index).status == .ok)
            }
            let refused = try await fixture.createNetwork("c", 3, project: 2)
            #expect(refused.status == .conflict)
            #expect(try refused.content.decode(ErrorBody.self).reason.contains("no free uplink address"))
            #expect(try await LogicalNetwork.query(on: fixture.app.db).count() == 2)
            #expect(try await fixture.createNetwork("c", 3, project: 2, externalAccess: false).status == .ok)
        }
    }

    @Test("Uplink addresses and floating IPs never collide, even in one subnet")
    func sharesSubnetWithFloatingIPs() async throws {
        try await withFixture { fixture in
            let pool = FloatingIPPool(
                name: "lan", cidr: "192.0.2.0/24", gateway: "192.0.2.1", siteID: try fixture.site.requireID(),
                organizationScope: .organization(try fixture.organization.requireID()))
            try await pool.save(on: fixture.app.db)
            func allocate() async throws -> String {
                try await fixture.app.db.transaction { db in
                    let address = try await IPAMService.allocateFloatingIP(for: pool, on: db)
                    try await FloatingIP(
                        poolID: pool.requireID(), address: address, projectID: fixture.projects[0].requireID()
                    ).save(on: db)
                    return address
                }
            }
            #expect(try await allocate() == "192.0.2.2")

            #expect(try await fixture.setRange("192.0.2.0/29").status == .ok)
            let network = try await fixture.createNetwork("a", 1, project: 0).content.decode(NetworkResponse.self)
            #expect(network.uplinkAddress == "192.0.2.3")
            #expect(try await allocate() == "192.0.2.8")

            // The pool moved after the request read it: its new site's range counts.
            let elsewhere = try await TestDataBuilder(db: fixture.app.db).createSite(
                name: "Elsewhere", organizationScope: .organization(fixture.organization.requireID()))
            elsewhere.uplinkCIDR = "192.0.2.8/29"
            try await elsewhere.save(on: fixture.app.db)
            let moved = try #require(try await FloatingIPPool.find(pool.requireID(), on: fixture.app.db))
            moved.$site.id = try elsewhere.requireID()
            try await moved.save(on: fixture.app.db)
            #expect(try await allocate() == "192.0.2.3")
            for expected in 4...7 { #expect(try await allocate() == "192.0.2.\(expected)") }
            #expect(try await allocate() == "192.0.2.16")
        }
    }

    @Test("A pool cannot bring addresses that project routers at the site already have")
    func poolAdmission() async throws {
        try await withFixture { fixture in
            #expect(try await fixture.setRange("192.0.2.16/28").status == .ok)
            #expect(try await fixture.createNetwork("a", 1, project: 0).status == .ok)
            #expect(try await fixture.addresses() == ["A": "192.0.2.17"])

            struct Pool: Content {
                var name = "Public"
                var cidr = "192.0.2.0/24"
                var gateway: String?
                let siteId: UUID
                var organizationId: UUID?
            }
            let siteID = try fixture.site.requireID()
            let organizationID = try fixture.organization.requireID()
            let create = try await fixture.send(
                .POST, "/api/floating-ip-pools",
                body: Pool(gateway: "192.0.2.17", siteId: siteID, organizationId: organizationID))
            #expect(create.status == .conflict)

            let elsewhere = try await TestDataBuilder(db: fixture.app.db).createSite(
                name: "Elsewhere", organizationScope: .organization(organizationID))
            let pool = FloatingIPPool(
                name: "Public", cidr: "192.0.2.0/24", gateway: "192.0.2.1", siteID: try elsewhere.requireID(),
                organizationScope: .organization(organizationID))
            try await pool.save(on: fixture.app.db)
            let floatingIP = FloatingIP(
                poolID: try pool.requireID(), address: "192.0.2.17", projectID: try fixture.projects[1].requireID())
            try await floatingIP.save(on: fixture.app.db)

            let path = "/api/floating-ip-pools/\(try pool.requireID())"
            let refused = try await fixture.send(.PUT, path, body: Pool(gateway: "192.0.2.1", siteId: siteID))
            #expect(refused.status == .conflict)
            #expect(try refused.content.decode(ErrorBody.self).reason.contains("192.0.2.17"))

            // Another address in the range is fine: routers then skip it.
            floatingIP.address = "192.0.2.18"
            try await floatingIP.save(on: fixture.app.db)
            let moved = try await fixture.send(.PUT, path, body: Pool(gateway: "192.0.2.1", siteId: siteID))
            #expect(moved.status == .ok)
            #expect(try await fixture.createNetwork("b", 2, project: 1).status == .ok)
            #expect(try await fixture.addresses() == ["A": "192.0.2.17", "B": "192.0.2.19"])
            let gateway = try await fixture.send(.PUT, path, body: Pool(gateway: "192.0.2.19", siteId: siteID))
            #expect(gateway.status == .conflict)
        }
    }

    @Test("Desired state carries the address to every network with external access")
    func reachesDesiredState() async throws {
        try await withFixture { fixture in
            #expect(try await fixture.setRange("192.0.2.16/28", "2001:db8::40/122").status == .ok)
            #expect(try await fixture.createNetwork("open", 1, project: 0).status == .ok)
            #expect(try await fixture.createNetwork("closed", 2, project: 0, externalAccess: false).status == .ok)
            let agentID = try await TestDataBuilder(db: fixture.app.db).registerAgent(
                on: fixture.app, named: "uplink-agent", siteID: fixture.site.requireID())
            fixture.site.$networkControllerAgent.id = UUID(uuidString: agentID)
            try await fixture.site.save(on: fixture.app.db)

            let state = try await DesiredStateAssembler(app: fixture.app)
                .assemble(agentId: agentID)
            let networks = Dictionary(uniqueKeysWithValues: state.networks.values.map { ($0.name, $0) })
            #expect(networks["open"]?.optionalUplinkAddress == "192.0.2.17")
            #expect(networks["open"]?.optionalUplinkAddress6 == "2001:db8::41")
            #expect(networks["closed"] != nil && networks["closed"]?.optionalUplinkAddress == nil)
        }
    }

    @Test("A sync never pairs a network's generation with another generation's address")
    func generationMatchesAddress() async throws {
        try await withFixture { fixture in
            #expect(try await fixture.setRange("192.0.2.16/28").status == .ok)
            #expect(try await fixture.createNetwork("open", 1, project: 0).status == .ok)
            let agentID = try await TestDataBuilder(db: fixture.app.db).registerAgent(
                on: fixture.app, named: "uplink-agent", siteID: fixture.site.requireID())
            let siteID = try fixture.site.requireID()

            async let changes: Void = {
                for index in 0..<60 {
                    let cidr = index.isMultiple(of: 2) ? "192.0.2.32/28" : "192.0.2.16/28"
                    try await fixture.app.db.transaction { db in
                        try await SiteUplinkAddressService.setRange((cidr, nil), siteID: siteID, on: db)
                    }
                }
            }()
            var addresses: [Int64: Set<String>] = [:]
            for _ in 0..<60 {
                let state = try await DesiredStateAssembler(app: fixture.app).assemble(agentId: agentID)
                let network = try #require(state.networks.values.first { $0.name == "open" })
                addresses[network.generation, default: []].insert(try #require(network.optionalUplinkAddress))
            }
            try await changes
            // Each change moves the network, so odd and even generations differ.
            let odd = Set(addresses.filter { !$0.key.isMultiple(of: 2) }.values.joined())
            let even = Set(addresses.filter { $0.key.isMultiple(of: 2) }.values.joined())
            #expect(odd.count <= 1 && even.count <= 1 && odd.isDisjoint(with: even), "\(addresses)")
            #expect(addresses.count > 1)
        }
    }

    @Test("An address is not reported while the site's network controller would ignore it")
    func outdatedController() async throws {
        try await withFixture { fixture in
            #expect(try await fixture.setRange("192.0.2.16/28").status == .ok)
            let created = try await fixture.createNetwork("a", 1, project: 0).content.decode(NetworkResponse.self)
            #expect(created.uplinkAddress == "192.0.2.17" && created.uplinkWarning == nil)
            func read() async throws -> NetworkResponse {
                try await fixture.send(
                    .GET, "/api/networks/\(#require(created.id))", body: String?.none
                ).content.decode(NetworkResponse.self)
            }

            let builder = TestDataBuilder(db: fixture.app.db)
            _ = try await builder.registerAgent(
                on: fixture.app, named: "old-agent", siteID: fixture.site.requireID())
            let warning = SiteUplinkAddressService.outdatedControllerWarning("old-agent")
            let outdated = try await read()
            #expect(outdated.uplinkAddress == nil && outdated.uplinkWarning == warning)
            #expect(try await fixture.current().warning == warning)

            _ = try await builder.registerAgent(
                on: fixture.app, named: "old-agent",
                protocolCapabilities: [AgentProtocolCompatibility.uplinkAddresses],
                siteID: fixture.site.requireID())
            let updated = try await read()
            #expect(updated.uplinkAddress == "192.0.2.17" && updated.uplinkWarning == nil)
            #expect(try await fixture.current().warning == nil)
        }
    }

    @Test("Projects on old switches move when asked, and a failure is shown until the next request")
    func movesToTheUplinkSwitch() async throws {
        try await withFixture { fixture in
            func requestMove(token: String? = nil) async throws -> TestingHTTPResponse {
                try await fixture.send(.POST, fixture.path + "/move", token: token, body: String?.none)
            }
            func refusal() async throws -> String {
                let response = try await requestMove()
                #expect(response.status == .conflict)
                return try response.content.decode(ErrorBody.self).reason
            }
            #expect(try await requestMove(token: fixture.memberToken).status == .forbidden)

            var networks: [UUID] = []
            for index in 0..<2 {
                let network = try await fixture.createNetwork("n\(index)", index + 1, project: index)
                networks.append(try #require(try network.content.decode(NetworkResponse.self).id))
            }
            #expect(try await refusal().contains("range"))
            #expect(try await fixture.setRange("192.0.2.16/28").status == .ok)
            #expect(try await refusal().contains("no network controller"))

            let builder = TestDataBuilder(db: fixture.app.db)
            let siteID = try fixture.site.requireID()
            let current = [
                AgentProtocolCompatibility.uplinkAddresses, AgentProtocolCompatibility.uplinkSwitchMove,
            ]
            let controller = try await builder.registerAgent(
                on: fixture.app, named: "controller", protocolCapabilities: current, siteID: siteID)
            _ = try await builder.registerAgent(on: fixture.app, named: "old-agent", siteID: siteID)
            #expect(try await refusal().contains("old-agent"))
            _ = try await builder.registerAgent(
                on: fixture.app, named: "old-agent", protocolCapabilities: current, siteID: siteID)

            func report(_ states: [ObservedUplinkSwitch], from agentID: String) async throws {
                let observations = zip(networks, states).map { networkID, state in
                    var observed = ObservedNetworkState(id: networkID, observedGeneration: 0, status: .active)
                    observed.optionalUplinkSwitch = state
                    return observed
                }
                try await ObservedStateApplier(app: fixture.app).applyObservedNetworks(
                    observations, reportedBy: agentID, at: .testing(Date()), on: fixture.app.db)
            }
            func states() async throws -> [UplinkSwitchState?] {
                try await fixture.current().addresses.map(\.uplinkSwitch)
            }
            func sentAttempts() async throws -> Set<UInt32?> {
                let state = try await DesiredStateAssembler(app: fixture.app).assemble(agentId: controller)
                return Set(state.networks.values.map(\.optionalUplinkMoveAttempt))
            }
            let own = ObservedUplinkSwitch(isShared: false)
            let shared = ObservedUplinkSwitch(isShared: true)
            #expect(try await states() == [nil, nil])
            try await report([own, own], from: controller)
            #expect(try await states() == [.own, .own])
            #expect(try await sentAttempts() == [nil])

            // The second request falls into the first move.
            for _ in 0..<2 { #expect(try await requestMove().status == .ok) }
            #expect(try await states() == [.moving, .moving])
            #expect(try await sentAttempts() == [1])

            let failed = ObservedUplinkSwitch(isShared: false, failedMoveAttempt: 1, moveError: "no answer")
            try await report([shared, failed], from: controller)
            try await report([own, shared], from: UUID().uuidString)
            #expect(try await states() == [.shared, .own])
            #expect(try await fixture.current().addresses.map(\.moveError) == [nil, "no answer"])

            #expect(try await requestMove().status == .ok)
            #expect(try await states() == [.shared, .moving])
            #expect(try await fixture.current().addresses.map(\.moveError) == [nil, nil])
            #expect(try await sentAttempts() == [2])
            try await report([shared, shared], from: controller)
            #expect(try await states() == [.shared, .shared])
        }
    }

    @Test("Bad ranges are refused, and only a site's managers see or set one")
    func validationAndAccess() async throws {
        try await withFixture { fixture in
            for (cidr, cidr6) in [
                ("192.0.2.0/31", nil), ("10.0.0.0/8", nil), ("nonsense", nil), (nil, "2001:db8::/120"),
                ("192.0.2.0/28", "2001:db8::/64"),
            ] as [(String?, String?)] {
                let response = try await fixture.setRange(cidr, cidr6)
                #expect(response.status == .badRequest)
            }
            let set = try await fixture.setRange("192.0.2.0/28", token: fixture.memberToken)
            let read = try await fixture.send(
                .GET, fixture.path, token: fixture.memberToken, body: String?.none)
            let managerRead = try await fixture.send(.GET, fixture.path, body: String?.none)
            #expect([set.status, read.status, managerRead.status] == [.forbidden, .forbidden, .ok])
        }
    }
}
