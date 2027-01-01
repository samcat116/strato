import AppTestSupport
import Fluent
import StratoShared
import Testing
import Vapor
import VaporTesting

@testable import App

/// The uplink settings that a site's hosts share (STR-433).
@Suite("Site uplink settings", .serialized, .postgresFixture)
struct SiteUplinkTests {
    private struct Fixture {
        let app: Application
        let builder: TestDataBuilder
        let project: Project
        let site: Site
        let token: String
        let memberToken: String

        func send<Body: Content>(
            _ method: HTTPMethod, _ path: String, token: String? = nil, body: Body?
        ) async throws -> TestingHTTPResponse {
            try await request(method, "/api/sites/\(try site.requireID())/\(path)", token: token, body: body)
        }

        func request<Body: Content>(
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

        func set(
            _ gateway: String?, _ gateway6: String? = nil, type: SiteUplinkKind? = .lan, hosts: [UUID]? = nil,
            asNumber: Int64? = nil, shared: String? = nil, shared6: String? = nil, token: String? = nil
        ) async throws -> TestingHTTPResponse {
            try await send(
                .PUT, "uplink", token: token,
                body: UpdateSiteUplinkRequest(
                    type: type, gateway: gateway, gateway6: gateway6, asNumber: asNumber, sharedAddress: shared,
                    sharedAddress6: shared6, gatewayHostIds: hosts))
        }

        func setRange(_ cidr: String?, _ cidr6: String? = nil) async throws -> TestingHTTPResponse {
            try await send(
                .PUT, "uplink-addresses", body: UpdateSiteUplinkAddressesRequest(cidr: cidr, cidr6: cidr6))
        }

        func current() async throws -> SiteUplinkResponse {
            try await SiteUplinkService.response(for: site.requireID(), on: app.db)
        }

        /// Returns the agent's ID.
        func addAgent(
            _ name: String,
            capabilities: [String] = [
                AgentProtocolCompatibility.siteUplink, AgentProtocolCompatibility.peeredSite,
                AgentProtocolCompatibility.bgpSite,
            ]
        ) async throws -> String {
            _ = try await builder.registerAgent(
                on: app, named: name, protocolCapabilities: capabilities, siteID: site.requireID())
            return try #require(try await Agent.query(on: app.db).filter(\.$name == name).first())
                .requireID().uuidString
        }

        /// Sends a heartbeat of the agent.
        func beat(
            _ agentID: String, chassisName: String? = nil, uplinkReady: Bool? = nil, nat64Ready: Bool? = nil,
            addresses: [String]? = nil
        ) async throws {
            let agent = try #require(try await Agent.find(UUID(uuidString: agentID), on: app.db))
            try await app.agentService.updateAgentHeartbeat(
                AgentHeartbeatMessage(
                    agentId: agentID, resources: agent.resources, chassisName: chassisName, uplinkReady: uplinkReady,
                    nat64Ready: nat64Ready, hostAddresses: addresses),
                fromAgentKey: agent.identity.key)
        }

        func gatewayHosts() async throws -> [String]? {
            try await SiteUplinkService.desired(siteID: site.requireID(), secrets: app.secretsEncryption, on: app.db)?
                .gatewayHosts.values.map(\.name)
        }

        func desired(_ agentID: String) async throws -> DesiredSiteUplink? {
            try await DesiredStateAssembler(app: app).assemble(agentId: agentID).optionalSiteUplink
        }

        func addPool(_ cidr: String, at other: Site? = nil) async throws -> FloatingIPPool {
            let pool = FloatingIPPool(
                name: cidr, cidr: cidr, gateway: nil, siteID: try (other ?? site).requireID(),
                organizationScope: try #require(site.organizationScope))
            try await pool.save(on: app.db)
            return pool
        }
    }

    private struct ErrorBody: Content { let reason: String }

    private func withFixture(_ test: (Fixture) async throws -> Void) async throws {
        try await withTestApp { app in
            let builder = TestDataBuilder(db: app.db)
            let admin = try await builder.createUser(
                username: "uplink-admin", email: "uplink@example.com", isSystemAdmin: true)
            let member = try await builder.createUser(username: "uplink-member", email: "member@example.com")
            let organization = try await builder.createOrganization(name: "Uplink")
            try await builder.addUserToOrganization(user: member, organization: organization, role: "member")
            let project = try await builder.createProject(name: "A", description: "", organization: organization)
            let site = try await builder.createSite(
                name: "Uplink site", organizationScope: .organization(organization.requireID()))
            try await test(
                Fixture(
                    app: app, builder: builder, project: project, site: site,
                    token: try await admin.generateAPIKey(on: app.db),
                    memberToken: try await member.generateAPIKey(on: app.db)))
        }
    }

    @Test("NAT64 is opt-in, independently gated and recovers without reassigning hosts")
    func nat64() async throws {
        try await withFixture { f in
            let caps = [AgentProtocolCompatibility.siteUplink, AgentProtocolCompatibility.nat64]
            let a = try await f.addAgent("a", capabilities: caps)
            let b = try await f.addAgent("b", capabilities: caps)
            #expect(try await f.current().nat64 == .off)
            var request = UpdateSiteUplinkRequest(type: .lan, gateway: "192.0.2.1/24", nat64: .network)
            func put() async throws -> HTTPStatus {
                try await f.send(.PUT, "uplink", body: request).status
            }
            #expect(try await put() == .badRequest)
            request.gateway6 = "2001:db8::1/64"
            #expect(try await put() == .ok)
            #expect(try await f.current().nat64Prefix == "64:ff9b::/96")
            request.nat64Prefix = "2001:db8:1234::1/96"
            #expect(try await put() == .badRequest)
            request.nat64Prefix = "2001:db8:1234::/96"
            #expect(try await put() == .ok)
            let network = try #require(try await f.desired(a)?.optionalTranslation)
            #expect(!network.managed && network.synthesize && !network.runTranslator)
            #expect(network.prefix == request.nat64Prefix)
            request.nat64 = .gateway
            #expect(try await put() == .badRequest)
            request.nat64Prefix = nil
            request.gateway6 = nil
            #expect(try await put() == .ok)
            try await f.beat(a, chassisName: "a", uplinkReady: true, nat64Ready: true, addresses: ["192.0.2.4/24"])
            try await f.beat(b, chassisName: "b", uplinkReady: true, nat64Ready: false, addresses: ["192.0.2.5/24"])
            #expect(try await f.gatewayHosts() == ["a"])
            let recovering = try #require(try await f.desired(b)?.optionalTranslation)
            #expect(recovering.runTranslator && recovering.translateAll && recovering.synthesize)
            #expect(recovering.addresses.values == ["192.0.2.1", "192.0.2.4", "192.0.2.5"])
            try await f.beat(a, nat64Ready: false)
            #expect(try await f.gatewayHosts() == [])
            #expect(try await f.desired(b)?.translation.synthesize == false)
            try await f.beat(b, nat64Ready: true)
            #expect(try await f.gatewayHosts() == ["b"])
            let joining = try await f.addAgent("joining", capabilities: caps)
            #expect(try await f.desired(b)?.translation.runTranslator == false)
            try await f.beat(joining, addresses: ["192.0.2.6/24"])
            let ready = try #require(try await f.desired(b)?.optionalTranslation)
            #expect(ready.runTranslator && ready.addresses.values.contains("192.0.2.6"))
            request.nat64 = .off
            #expect(try await put() == .ok)
            #expect(try await f.desired(a)?.hasTranslation == false)
            #expect(try await f.gatewayHosts() == ["a", "b"])
            _ = try await f.addAgent("old")
            request.nat64 = .gateway
            #expect(try await put() == .conflict)
        }
    }

    @Test("Gateway handoff migration assigns revisions to existing sites without changing their uplink")
    func handoffMigration() async throws {
        try await withFixture { f in
            #expect(try await f.set("192.0.2.1/24").status == .ok)
            let before = try #require(try await f.current().uplinkRevision)
            try await f.app.db.transaction { db in
                try await AddGatewayHandoff().revert(on: db)
                try await AddGatewayHandoff().prepare(on: db)
            }
            let after = try await f.current()
            #expect(try #require(after.uplinkRevision) != before)
            #expect(after.gateway == "192.0.2.1/24")
            #expect(after.handoffPhase == nil)
        }
    }

    @Test("A LAN handoff prepares both translators, waits for OVN and fences stale retirement")
    func plannedGatewayHandoff() async throws {
        try await withFixture { f in
            let caps = [AgentProtocolCompatibility.siteUplink, AgentProtocolCompatibility.nat64]
            let a = try await f.addAgent("a", capabilities: caps)
            let b = try await f.addAgent("b", capabilities: caps)
            let source = try #require(UUID(uuidString: a))
            let destination = try #require(UUID(uuidString: b))
            f.site.$networkControllerAgent.id = source
            try await f.site.save(on: f.app.db)
            let network = try await f.builder.createNetwork(name: "egress", project: f.project, site: f.site)
            let id = try network.requireID()
            network.externalAccess = true
            try await network.save(on: f.app.db)
            var request = UpdateSiteUplinkRequest(
                type: .lan, gateway: "192.0.2.1/24", gatewayHostIds: [source], nat64: .gateway)
            func put() async throws -> HTTPStatus {
                try await f.send(.PUT, "uplink", body: request).status
            }
            #expect(try await put() == .ok)
            try await f.beat(a, chassisName: "a", uplinkReady: true, nat64Ready: true, addresses: ["192.0.2.4/24"])
            try await f.beat(b, chassisName: "b", uplinkReady: true, nat64Ready: true, addresses: ["192.0.2.5/24"])
            #expect(try await f.desired(b)?.translation.runTranslator == false)
            request.gatewayHostIds = [source, destination]
            request.uplinkRevision = try await f.current().uplinkRevision
            request.handoffDestinationId = destination
            request.handoffPhase = .prepare
            let denied = try await f.send(.PUT, "uplink", token: f.memberToken, body: request)
            #expect(denied.status == .forbidden)
            #expect(try await put() == .ok)
            #expect(try await put() == .conflict)
            #expect(try await f.gatewayHosts() == ["a"])
            #expect(try await f.desired(a)?.translation.runTranslator == true)
            #expect(try await f.desired(b)?.translation.runTranslator == true)
            #expect(try await f.desired(b)?.translation.synthesize == true)

            request.handoffPhase = .place
            request.uplinkRevision = try await f.current().uplinkRevision
            request.handoffVerified = true
            // A pre-prepare heartbeat cannot qualify the destination.
            #expect(try await put() == .conflict)
            try await f.beat(b, nat64Ready: true)
            request.handoffVerified = false
            #expect(try await put() == .conflict)
            request.handoffVerified = true
            #expect(try await put() == .ok)
            #expect(try await f.gatewayHosts() == ["b"])
            #expect(try await f.desired(a)?.translation.runTranslator == true)
            try await f.beat(b, nat64Ready: false)
            #expect(try await f.gatewayHosts() == ["a"])
            try await f.beat(b, nat64Ready: true)

            request.handoffPhase = .retire
            request.gatewayHostIds = [destination]
            request.uplinkRevision = try await f.current().uplinkRevision
            let generation = try #require(try await LogicalNetwork.find(id, on: f.app.db)).generation
            func report(_ chassis: String, _ observed: Int64) async throws {
                var state = ObservedNetworkState(id: id, observedGeneration: observed, status: .active)
                state.optionalGatewayChassis = chassis
                try await f.app.observedStateApplier.applyObservedNetworks(
                    [state], reportedBy: a, at: ClusterClock.read(on: f.app.db), on: f.app.db)
            }
            try await report("a", generation)
            #expect(try await put() == .conflict)
            try await report("b", generation - 1)
            #expect(try await put() == .conflict)
            #expect(try await f.desired(a)?.translation.runTranslator == true)
            try await report("b", generation)
            // A new chassis under the same agent ID has not been verified.
            try await f.beat(b, chassisName: "replacement", uplinkReady: true, nat64Ready: true)
            #expect(try await f.gatewayHosts() == ["a"])
            #expect(try await put() == .conflict)
            try await f.beat(b, chassisName: "b", uplinkReady: true, nat64Ready: true)
            try await report("b", generation)
            #expect(try await put() == .ok)
            #expect(try await f.desired(a)?.translation.runTranslator == false)
            #expect(try await f.current().handoffPhase == nil)

            // Start the reverse move, then revoke the destination through ordinary PUT.
            request.handoffPhase = .prepare
            request.handoffVerified = nil
            request.handoffDestinationId = source
            request.gatewayHostIds = [source, destination]
            request.uplinkRevision = try await f.current().uplinkRevision
            #expect(try await put() == .ok)
            request.uplinkRevision = try await f.current().uplinkRevision
            request.handoffPhase = .place
            request.handoffVerified = true
            try await f.beat(a, nat64Ready: true)
            let restarted = try #require(try await Site.find(f.site.requireID(), on: f.app.db))
            let plan = try #require(restarted.gatewayHandoff)
            #expect(plan.phase == .prepare)
            let deadline = ClusterInstant.testing(Date(timeIntervalSince1970: TimeInterval(plan.deadline)))
            #expect(!plan.isCurrent(epoch: restarted.networkControllerEpoch, at: deadline))
            restarted.gatewayHandoff = GatewayHandoff(
                source: plan.source, destination: plan.destination, destinationChassis: plan.destinationChassis,
                controllerEpoch: plan.controllerEpoch, phase: plan.phase, deadline: 0)
            try await restarted.save(on: f.app.db)
            #expect(try await put() == .conflict)
            #expect(try await f.gatewayHosts() == ["b"])
            restarted.gatewayHandoff = plan
            restarted.$networkControllerAgent.id = destination
            try await restarted.save(on: f.app.db)
            #expect(try await put() == .conflict)
            let revocation = UpdateSiteUplinkRequest(
                type: .lan, gateway: "192.0.2.1/24", gatewayHostIds: [destination], nat64: .gateway)
            #expect(try await f.send(.PUT, "uplink", body: revocation).status == .ok)
            #expect(try await put() == .conflict)
            #expect(try await f.desired(a)?.translation.runTranslator == false)
            #expect(try await f.gatewayHosts() == ["b"])
        }
    }

    @Test("Turning NAT64 on leaves a gateway where it is until its host has answered (#2298)")
    func nat64KeepsGateways() async throws {
        try await withFixture { f in
            let caps = [AgentProtocolCompatibility.siteUplink, AgentProtocolCompatibility.nat64]
            let a = try await f.addAgent("a", capabilities: caps)
            let b = try await f.addAgent("b", capabilities: caps)
            let idle = try await f.addAgent("idle", capabilities: caps)
            for (id, name) in [(a, "a"), (b, "b"), (idle, "idle")] {
                // What a host said while NAT64 was on earlier doesn't count.
                try await f.beat(
                    id, chassisName: name, uplinkReady: true, nat64Ready: name == "idle", addresses: ["192.0.2.4/24"])
            }
            for name in ["a", "b"] {
                let project = try await f.builder.createProject(
                    name: "On \(name)", description: "",
                    organization: #require(try await Organization.query(on: f.app.db).first()))
                let network = try await f.builder.createNetwork(name: "on-\(name)", project: project, site: f.site)
                network.externalAccess = true
                network.gatewayChassis = name
                try await network.save(on: f.app.db)
            }
            var request = UpdateSiteUplinkRequest(type: .lan, gateway: "192.0.2.1/24", nat64: .off)
            #expect(try await f.send(.PUT, "uplink", body: request).status == .ok)
            #expect(try await f.gatewayHosts() == ["a", "b", "idle"])

            request.nat64 = .gateway
            #expect(try await f.send(.PUT, "uplink", body: request).status == .ok)
            #expect(try await f.gatewayHosts() == ["a", "b"])
            #expect(try await f.desired(a)?.translation.synthesize == false)
            // A heartbeat from before the agent has tried says nothing.
            try await f.beat(b)
            try await f.beat(a, nat64Ready: true)
            #expect(try await f.gatewayHosts() == ["a", "b"])
            #expect(try await f.desired(a)?.translation.synthesize == false)
            // An unrelated change of the settings doesn't ask again.
            request.gateway = "192.0.2.2/24"
            #expect(try await f.send(.PUT, "uplink", body: request).status == .ok)
            let agent = try #require(try await Agent.find(UUID(uuidString: b), on: f.app.db))
            agent.status = .offline
            try await agent.save(on: f.app.db)
            #expect(try await f.gatewayHosts() == ["a"])
            #expect(try await f.desired(a)?.translation.synthesize == true)
            try await f.beat(b, nat64Ready: false)
            #expect(try await f.gatewayHosts() == ["a"])
            try await f.beat(b, nat64Ready: true)
            try await f.beat(idle, nat64Ready: true)
            #expect(try await f.gatewayHosts() == ["a", "b", "idle"])
        }
    }

    @Test("DNS64 follows external IPv6-only networks in the same snapshot as their uplink")
    func dns64Scope() async throws {
        try await withFixture { f in
            let agent = try await f.addAgent(
                "host", capabilities: [AgentProtocolCompatibility.siteUplink, AgentProtocolCompatibility.nat64])
            let request = UpdateSiteUplinkRequest(
                type: .lan, gateway: "192.0.2.1/24", gateway6: "2001:db8::1/64", nat64: .network)
            #expect(try await f.send(.PUT, "uplink", body: request).status == .ok)
            let external = try LogicalNetwork(
                name: "v6", subnet: nil, subnet6: "fd12::/64", gateway6: "fd12::1",
                projectID: f.project.requireID(), siteID: f.site.requireID())
            try await external.save(on: f.app.db)
            let dual = try await f.builder.createNetwork(
                name: "dual", project: f.project, subnet6: "fd13::/64", gateway6: "fd13::1", site: f.site)
            func eligible() async throws -> [String]? {
                try await DesiredStateAssembler(app: f.app).networkSnapshot(
                    ids: [external.requireID(), dual.requireID()], siteID: f.site.requireID(),
                    agentID: #require(UUID(uuidString: agent)), on: f.app.db
                ).siteUplink?.translation.networks.values
            }
            #expect(try await eligible() == [external.requireID().uuidString])
            external.externalAccess = false
            try await external.save(on: f.app.db)
            #expect(try await eligible() == [])
        }
    }

    @Test("Every agent of the site gets the same settings, and a change changes what it is served")
    func reachesEveryAgent() async throws {
        try await withFixture { fixture in
            let agents = [try await fixture.addAgent("host-b"), try await fixture.addAgent("host-a")]
            for agent in agents { #expect(try await fixture.desired(agent) == nil) }
            try await fixture.beat(agents[0], chassisName: "ovn-b", uplinkReady: true)
            try await fixture.beat(agents[1], chassisName: "ovn-a", uplinkReady: true)

            _ = try await fixture.addPool("198.51.100.0/24")
            #expect(try await fixture.setRange("192.0.2.16/28", "2001:db8::40/122").status == .ok)
            // Not in canonical form, which is what agents compare.
            #expect(try await fixture.set("192.0.2.1/24", "2001:DB8:0::1/64").status == .ok)
            let expected = DesiredSiteUplink(
                type: .lan, gatewayCIDR: "192.0.2.1/24", gatewayCIDR6: "2001:db8::1/64",
                addressPools: ["192.0.2.16/28", "198.51.100.0/24", "2001:db8::40/122"],
                gatewayHosts: [
                    SiteUplinkGatewayHost(agentId: try #require(UUID(uuidString: agents[1])), name: "host-a"),
                    SiteUplinkGatewayHost(agentId: try #require(UUID(uuidString: agents[0])), name: "host-b"),
                ],
                hosts: [
                    SiteUplinkHost(
                        agentId: try #require(UUID(uuidString: agents[1])), name: "host-a", chassisName: "ovn-a"),
                    SiteUplinkHost(
                        agentId: try #require(UUID(uuidString: agents[0])), name: "host-b", chassisName: "ovn-b"),
                ])
            for agent in agents { #expect(try await fixture.desired(agent) == expected) }

            func digest() async throws -> String {
                try await DesiredStateDigest.digest(
                    of: DesiredStateAssembler(app: fixture.app).assemble(agentId: agents[0]))
            }
            let before = try await digest()
            #expect(try await digest() == before)
            let onlyB = try #require(UUID(uuidString: agents[0]))
            #expect(try await fixture.set("192.0.2.2/24", hosts: [onlyB]).status == .ok)
            #expect(try await digest() != before)
            for agent in agents {
                let changed = try #require(try await fixture.desired(agent))
                #expect(changed.gatewayCidr == "192.0.2.2/24" && changed.optionalGatewayCidr6 == nil)
                #expect(changed.gatewayHosts.values.map(\.name) == ["host-b"])
            }

            #expect(try await fixture.set(nil, type: nil).status == .ok)
            for agent in agents { #expect(try await fixture.desired(agent) == nil) }
        }
    }

    @Test("Only hosts with a working uplink that nobody took offline are gateways")
    func usableGatewayHosts() async throws {
        try await withFixture { fixture in
            let a = try await fixture.addAgent("a")
            let b = try await fixture.addAgent("b")
            #expect(try await fixture.set("192.0.2.1/24").status == .ok)
            // Neither agent has checked its uplink yet, but every host is listed.
            #expect(try await fixture.gatewayHosts() == [])
            #expect(try await fixture.desired(a)?.hosts.values.map(\.name) == ["a", "b"])

            try await fixture.beat(a, chassisName: "ovn-a", uplinkReady: true)
            try await fixture.beat(b, chassisName: "ovn-b", uplinkReady: false)
            #expect(try await fixture.gatewayHosts() == ["a"])
            #expect(try await fixture.current().hosts.map(\.canCarryTraffic) == [true, false])
            try await fixture.beat(b, uplinkReady: true)
            #expect(try await fixture.gatewayHosts() == ["a", "b"])

            // An agent that restarts or loses its connection moves nothing.
            try await fixture.beat(a)
            try await Agent.query(on: fixture.app.db).filter(\.$name == "a").set(\.$status, to: .offline).update()
            #expect(try await fixture.gatewayHosts() == ["a", "b"])

            func act(_ action: String) async throws -> HTTPStatus {
                var status = HTTPStatus.internalServerError
                try await fixture.app.test(.POST, "/api/agents/\(a)/actions/\(action)") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: fixture.token)
                } afterResponse: {
                    status = $0.status
                }
                return status
            }
            #expect([.noContent, .accepted].contains(try await act("force-offline")))
            #expect(try await fixture.gatewayHosts() == ["b"])
            let listed = try #require(try await fixture.desired(b)).hosts.values
            #expect(listed.map(\.optionalChassisName) == ["ovn-a", "ovn-b"])
            // It has to show that its uplink works after the maintenance.
            #expect(try await act("resume") == .noContent)
            #expect(try await fixture.addAgent("a") == a)
            #expect(try await fixture.gatewayHosts() == ["b"])
            try await fixture.beat(a, uplinkReady: true)
            #expect(try await fixture.gatewayHosts() == ["a", "b"])
        }
    }

    @Test("The response names the host that is each project's gateway now")
    func projectGateways() async throws {
        try await withFixture { fixture in
            let controller = try await fixture.addAgent("controller")
            let other = try await fixture.addAgent("other")
            try await fixture.beat(other, chassisName: "ovn-other", uplinkReady: true)
            fixture.site.$networkControllerAgent.id = UUID(uuidString: controller)
            try await fixture.site.save(on: fixture.app.db)
            let network = try await fixture.builder.createNetwork(
                name: "a", project: fixture.project, site: fixture.site)
            let id = try network.requireID()
            func gateways() async throws -> [String?] { try await fixture.current().projectGateways.map(\.hostName) }
            #expect(try await gateways() == [nil])

            func report(_ chassis: String?, by agentID: String) async throws {
                // A failed sync says nothing about where the gateway is.
                var observed = ObservedNetworkState(
                    id: id, observedGeneration: 0, status: .error, lastError: "no", failedGeneration: 1)
                observed.optionalGatewayChassis = chassis
                try await fixture.app.observedStateApplier.applyObservedNetworks(
                    [observed], reportedBy: agentID, at: ClusterClock.read(on: fixture.app.db), on: fixture.app.db)
            }
            try await report("ovn-other", by: other)
            #expect(try await gateways() == [nil])
            try await report("ovn-other", by: controller)
            let gateway = try #require(try await fixture.current().projectGateways.first)
            #expect(gateway.projectName == "A" && gateway.hostName == "other")
            #expect(gateway.agentId?.uuidString == other)
            #expect(try await fixture.current().warnings.isEmpty)

            try await Agent.query(on: fixture.app.db).filter(\.$name == "controller")
                .set(\.$status, to: .offline).update()
            let warning = try #require(try await fixture.current().warnings.first)
            #expect(warning.contains("network controller controller is not connected"))
            try await report(nil, by: controller)
            #expect(try await gateways() == [nil])

            network.externalAccess = false
            try await network.save(on: fixture.app.db)
            #expect(try await gateways().isEmpty)
        }
    }

    @Test("The response names hosts whose agent is too old, and a choice of gateway hosts that all left")
    func warnings() async throws {
        try await withFixture { fixture in
            let new = try #require(UUID(uuidString: try await fixture.addAgent("new")))
            _ = try await fixture.addAgent("old", capabilities: [])
            // Nothing to warn about while the site has no settings.
            #expect(try await fixture.current().warnings.isEmpty)
            #expect(try await fixture.set("192.0.2.1/24", hosts: [new]).status == .ok)

            let set = try await fixture.current()
            #expect(set.hosts.map(\.name) == ["new", "old"])
            #expect(set.hosts.map(\.isSupported) == [true, false])
            #expect(set.hosts.map(\.isGatewayHost) == [true, false])
            #expect(set.warnings.count == 1 && set.warnings[0].contains("old. Update"))

            let agent = try #require(try await Agent.query(on: fixture.app.db).filter(\.$name == "old").first())
            agent.dependencyObservations = [
                NodeDependencyObservation(
                    id: .siteUplink, role: .networking, desiredState: .required, ownership: .reconcile,
                    supervisorState: .notApplicable, compatibility: .compatible, functionalState: .unhealthy,
                    checkedAt: Date(), reason: .init(code: .functionalProbeFailed, message: "No card."),
                    affectedCapabilities: [])
            ]
            try await agent.save(on: fixture.app.db)
            #expect(try await fixture.current().warnings.last == "old has no working uplink: No card.")
            agent.dependencyObservations = []
            try await agent.save(on: fixture.app.db)

            try await Agent.query(on: fixture.app.db).filter(\.$id == new).delete()
            #expect(try await fixture.current().warnings.count == 2)
            let left = try #require(try await fixture.current().hosts.first)
            #expect(try await fixture.desired(left.agentId.uuidString)?.gatewayHosts.values.isEmpty == true)
        }
    }

    @Test("At a routed site the response names hosts and projects that aren't announced", arguments: [false, true])
    func routedWarnings(isRouted: Bool) async throws {
        try await withFixture { fixture in
            let controller = try await fixture.addAgent("host")
            fixture.site.$networkControllerAgent.id = UUID(uuidString: controller)
            fixture.site.uplinkCIDR = "192.0.2.16/28"
            fixture.site.uplinkType = isRouted ? .bgp : .lan
            fixture.site.uplinkGateway = "192.0.2.1/24"
            try await fixture.site.save(on: fixture.app.db)
            _ = try await fixture.builder.createNetwork(name: "a", project: fixture.project, site: fixture.site)
            try await fixture.app.db.transaction { db in
                try await SiteUplinkAddressService.refresh(siteID: fixture.site.requireID(), on: db)
            }
            #expect(try await fixture.current().warnings.isEmpty)

            let agent = try #require(try await Agent.query(on: fixture.app.db).first())
            func observe(_ state: NodeDependencyFunctionalState) async throws {
                agent.dependencyObservations = [
                    NodeDependencyObservation(
                        id: .frr, role: .networking, desiredState: .required, ownership: .reconcile,
                        supervisorState: .active, compatibility: .compatible, functionalState: state,
                        checkedAt: Date(), reason: .init(code: .functionalProbeFailed, message: "No VRRP."),
                        affectedCapabilities: [])
                ]
                try await agent.save(on: fixture.app.db)
            }
            try await observe(.healthy)
            #expect(try await fixture.current().warnings.isEmpty)
            try await observe(.degraded)
            #expect(
                try await fixture.current().warnings
                    == (isRouted ? ["Routing on host needs attention: No VRRP."] : []))
            try await observe(.healthy)

            func report(_ observed: ObservedUplinkSwitch) async throws -> [String] {
                try await SiteUplinkAddressService.record(
                    observed, siteID: fixture.site.requireID(), projectID: fixture.project.requireID(),
                    on: fixture.app.db)
                return try await fixture.current().warnings
            }
            let waiting = try await report(ObservedUplinkSwitch(isShared: false))
            #expect(waiting.count == (isRouted ? 1 : 0))
            #expect(waiting.allSatisfy { $0.contains("project A") && $0.contains("by itself") })
            let refused = try await report(
                ObservedUplinkSwitch(isShared: false, failedMoveAttempt: 0, moveError: "Not moved: ACLs."))
            #expect(refused.map { $0.hasSuffix("Not moved: ACLs.") } == (isRouted ? [true] : []))
            #expect(try await report(ObservedUplinkSwitch(isShared: true)).isEmpty)
        }
    }

    @Test("The range of uplink addresses and the gateway's subnet have to fit each other")
    func rangeInsideSubnet() async throws {
        try await withFixture { fixture in
            #expect(try await fixture.setRange("192.0.2.16/28", "2001:db8::40/122").status == .ok)
            let refused = try await fixture.set("198.51.100.1/24")
            #expect(refused.status == .conflict)
            #expect(try refused.content.decode(ErrorBody.self).reason.contains("192.0.2.16/28 is not inside"))
            #expect(try await fixture.set("192.0.2.17/29").status == .conflict)
            #expect(try await fixture.set("192.0.2.1/24", "2001:db8:1::1/64").status == .conflict)
            #expect(try await fixture.current().type == nil)

            #expect(try await fixture.set("192.0.2.1/24", "2001:db8::1/64").status == .ok)
            #expect(try await fixture.setRange("198.51.100.16/28").status == .conflict)
            #expect(try await fixture.setRange("192.0.2.32/28").status == .ok)
        }
    }

    @Test("Nothing else gets the gateway's address")
    func gatewayIsReserved() async throws {
        try await withFixture { fixture in
            #expect(try await fixture.setRange("192.0.2.0/28", "2001:db8::/126").status == .ok)
            let network = try await fixture.builder.createNetwork(
                name: "a", project: fixture.project, site: fixture.site)
            try await fixture.app.db.transaction { db in
                try await SiteUplinkAddressService.refresh(siteID: fixture.site.requireID(), on: db)
            }
            func addresses() async throws -> [String?] {
                let row = try await SiteUplinkAddress.query(on: fixture.app.db).first()
                return [row?.address, row?.address6]
            }
            #expect(try await addresses() == ["192.0.2.1", "2001:db8::1"])

            // The router gives the address up, and its network gets a new
            // generation so that an older sync can't undo the move.
            #expect(try await fixture.set("192.0.2.1/24", "2001:db8::1/64").status == .ok)
            #expect(try await addresses() == ["192.0.2.2", "2001:db8::2"])
            let moved = try #require(try await LogicalNetwork.find(network.requireID(), on: fixture.app.db))
            #expect(moved.generation == network.generation + 1)

            let pool = try await fixture.addPool("198.51.100.0/29")
            func allocate() async throws -> String {
                try await fixture.app.db.transaction { db in
                    let address = try await IPAMService.allocateFloatingIP(for: pool, on: db)
                    try await FloatingIP(
                        poolID: pool.requireID(), address: address, projectID: fixture.project.requireID()
                    ).save(on: db)
                    return address
                }
            }
            #expect(try await fixture.setRange(nil).status == .ok)
            #expect(try await fixture.set("198.51.100.1/24").status == .ok)
            #expect(try await allocate() == "198.51.100.2")
            #expect(try await fixture.set("198.51.100.2/24").status == .conflict)
        }
    }

    @Test("A pool can't bring the gateway's address to a site as a floating IP")
    func gatewayIsReservedFromMovedPool() async throws {
        try await withFixture { fixture in
            #expect(try await fixture.set("198.51.100.1/24").status == .ok)
            let elsewhere = try await fixture.builder.createSite(
                name: "elsewhere", organizationScope: #require(fixture.site.organizationScope))
            let pool = try await fixture.addPool("198.51.100.0/29", at: elsewhere)
            let floatingIP = FloatingIP(
                poolID: try pool.requireID(), address: "198.51.100.1", projectID: try fixture.project.requireID())
            try await floatingIP.save(on: fixture.app.db)

            func move() async throws -> HTTPStatus? {
                var status: HTTPStatus?
                try await fixture.app.test(.PUT, "/api/floating-ip-pools/\(try pool.requireID())") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: fixture.token)
                    try req.content.encode(
                        UpdateFloatingIPPoolRequest(gateway: nil, siteId: fixture.site.requireID()))
                } afterResponse: {
                    status = $0.status
                }
                return status
            }
            #expect(try await move() == .conflict)
            try await floatingIP.delete(on: fixture.app.db)
            #expect(try await move() == .ok)
        }
    }

    @Test("A peered site's hosts get each other's addresses and a password, and the operator gets the static routes")
    func peeredSite() async throws {
        try await withFixture { fixture in
            let ids = [
                try await fixture.addAgent("c"), try await fixture.addAgent("a"), try await fixture.addAgent("b"),
            ]
            for (index, id) in ids.enumerated() {
                try await fixture.beat(
                    id, chassisName: "ovn-\(index)", uplinkReady: true,
                    addresses: ["10.9.9.\(index)/24", "2001:db8:50::1\(index)/64", "192.168.50.1\(index)/24"])
            }
            _ = try await fixture.addPool("203.0.113.0/24")
            _ = try await fixture.addPool("198.51.100.0/28")
            _ = try await fixture.addPool("2001:db8:113::/64")
            #expect(try await fixture.setRange("203.0.113.16/28").status == .ok)

            func set(shared: String = "192.168.50.100") async throws -> TestingHTTPResponse {
                try await fixture.set(
                    "203.0.113.1/24", "2001:db8:113::1/64", type: .peered, shared: shared,
                    shared6: "2001:DB8:50::0:100")
            }
            let response = try await set()
            #expect(response.status == .ok, "\(response.body.string)")
            let settings = try response.content.decode(SiteUplinkResponse.self)
            #expect(settings.hosts.map(\.address) == ["192.168.50.11", "192.168.50.12", "192.168.50.10"])
            #expect(settings.warnings.isEmpty)
            // The range of uplink addresses is inside a pool.
            #expect(
                settings.staticRoutes == [
                    .init(destination: "198.51.100.0/28", nextHop: "192.168.50.100"),
                    .init(destination: "203.0.113.0/24", nextHop: "192.168.50.100"),
                    .init(destination: "2001:db8:113::/64", nextHop: "2001:db8:50::100"),
                ])

            let desired = try #require(try await fixture.desired(ids[0]))
            #expect(desired.uplinkType == .peered && desired.optionalAsNumber == 64512)
            #expect(desired.optionalSharedAddress == "192.168.50.100")
            #expect(desired.optionalSharedAddress6 == "2001:db8:50::100")
            #expect(desired.hosts.values.map(\.name) == ["a", "b", "c"])
            #expect(desired.hosts.values.map(\.optionalAddress) == settings.hosts.map(\.address))
            // The two that joined first.
            #expect(desired.hosts.values.filter { $0.optionalIsRouteReflector == true }.map(\.name) == ["a", "c"])
            let secret = try #require(desired.optionalPeerSecret)
            #expect((32...80).contains(secret.count))
            #expect(!response.body.string.contains(secret))
            #expect(try await fixture.desired(ids[1])?.optionalPeerSecret == secret)

            // Another edit keeps the sessions up. Leaving and coming back doesn't.
            #expect(try await set(shared: "192.168.50.101").status == .ok)
            #expect(try await fixture.desired(ids[0])?.optionalPeerSecret == secret)
            #expect(try await fixture.setRange(nil).status == .ok)
            #expect(try await fixture.set("203.0.113.1/24").status == .ok)
            let lan = try #require(try await fixture.desired(ids[0]))
            #expect(lan.optionalPeerSecret == nil && lan.optionalSharedAddress == nil && lan.optionalAsNumber == nil)
            #expect(lan.hosts.values.allSatisfy { $0.optionalAddress == nil && $0.optionalIsRouteReflector == nil })
            #expect(try await set().status == .ok)
            #expect(try await fixture.desired(ids[0])?.optionalPeerSecret != secret)
        }
    }

    @Test("A peered site is refused while its hosts are not all in one subnet, and a later change is a warning")
    func peeredSiteNeedsOneSubnet() async throws {
        try await withFixture { fixture in
            let a = try await fixture.addAgent("a")
            let b = try await fixture.addAgent("b")
            _ = try await fixture.addPool("203.0.113.0/24")
            #expect(try await fixture.setRange("203.0.113.16/28").status == .ok)
            func refusal(_ shared: String = "192.168.50.100", gateway: String = "203.0.113.1/24") async throws -> String
            {
                let response = try await fixture.set(gateway, type: .peered, shared: shared)
                guard response.status != .ok else { return "" }
                #expect(response.status == .conflict)
                return try response.content.decode(ErrorBody.self).reason
            }
            try await fixture.beat(a, addresses: ["192.168.50.11/24"])
            #expect(try await refusal().contains("b has not reported its addresses"))
            for other in ["192.168.51.12/24", "2001:db8::1/64"] {
                try await fixture.beat(b, addresses: [other])
                #expect(try await refusal().contains("b has no address in the subnet"))
            }
            try await fixture.beat(b, addresses: ["192.168.50.12/25"])
            #expect(try await refusal().contains("b is in the subnet 192.168.50.0/25"))
            try await fixture.beat(b, addresses: ["192.168.50.12/24"])
            #expect(try await refusal("192.168.50.255").contains("is not a host address"))
            #expect(try await refusal("192.168.50.12").contains("already b's own address"))
            #expect(try await refusal("203.0.113.9").contains("inside 203.0.113.0/24"))
            #expect(try await refusal(gateway: "192.168.50.1/24").contains("inside 192.168.50.1/24"))
            #expect(try await fixture.current().type == nil)
            #expect(try await refusal() == "")

            try await fixture.beat(b, addresses: ["192.168.51.12/24"])
            let warnings = try await fixture.current().warnings
            #expect(warnings.count == 1 && warnings[0].hasPrefix("b has no address in the subnet"))
            let hosts = try #require(try await fixture.desired(a)).hosts.values
            #expect(hosts.map(\.optionalAddress) == ["192.168.50.11", nil])
            #expect(hosts.map(\.optionalIsRouteReflector) == [true, nil])
            // A heartbeat without addresses comes from an agent that just started.
            try await fixture.beat(a)
            #expect(try await fixture.desired(a)?.hosts.values.first?.optionalAddress == "192.168.50.11")
        }
    }

    @Test("No range for VMs may take in a peered site's shared address later either")
    func rangesAvoidTheSharedAddress() async throws {
        try await withFixture { fixture in
            try await fixture.beat(try await fixture.addAgent("a"), addresses: ["192.168.50.11/24"])
            let set = try await fixture.set("203.0.113.1/24", type: .peered, shared: "192.168.50.100")
            #expect(set.status == .ok)

            func reason(_ response: TestingHTTPResponse) throws -> String {
                #expect(response.status == .conflict)
                return try response.content.decode(ErrorBody.self).reason
            }
            #expect(try reason(await fixture.setRange("192.168.50.96/28")).contains("inside 192.168.50.96/28"))

            let organizationID = try #require(fixture.site.$organization.id)
            func create(_ cidr: String) async throws -> TestingHTTPResponse {
                try await fixture.request(
                    .POST, "/api/floating-ip-pools",
                    body: CreateFloatingIPPoolRequest(
                        name: cidr, cidr: cidr, gateway: nil, siteId: fixture.site.requireID(),
                        organizationId: organizationID, organizationalUnitId: nil))
            }
            #expect(try reason(await create("192.168.50.0/24")).contains("inside 192.168.50.0/24"))
            #expect(try await create("198.51.100.0/24").status == .ok)

            let elsewhere = try await fixture.builder.createSite(
                name: "Elsewhere", organizationScope: .organization(organizationID))
            let pool = try await fixture.addPool("192.168.50.0/24", at: elsewhere)
            let move = try await fixture.request(
                .PUT, "/api/floating-ip-pools/\(try pool.requireID())",
                body: UpdateFloatingIPPoolRequest(gateway: nil, siteId: fixture.site.requireID()))
            #expect(try reason(move).contains("inside 192.168.50.0/24"))
        }
    }

    @Test("A host whose agent can't exchange routes keeps a site from being peered, and can't join one or be a gateway")
    func peeredSiteNeedsTheCapability() async throws {
        try await withFixture { fixture in
            let old = [AgentProtocolCompatibility.siteUplink]
            try await fixture.beat(try await fixture.addAgent("a"), addresses: ["192.168.50.11/24"])
            func set() async throws -> TestingHTTPResponse {
                try await fixture.set("203.0.113.1/24", type: .peered, shared: "192.168.50.100")
            }
            let outdated = try await fixture.addAgent("b", capabilities: old)
            let refused = try await set()
            #expect(refused.status == .conflict)
            #expect(try refused.content.decode(ErrorBody.self).reason.contains("too old for a peered site"))
            // At a LAN site it is as good as any other.
            #expect(try await fixture.set("203.0.113.1/24").status == .ok)
            try await fixture.beat(outdated, chassisName: "ovn-b", uplinkReady: true)
            #expect(try await fixture.gatewayHosts() == ["b"])

            try await Agent.query(on: fixture.app.db).filter(\.$name == "b").delete()
            #expect(try await set().status == .ok)

            // One that enrolls into the site is a member, with a warning.
            let enrolled = try await fixture.addAgent("c", capabilities: old)
            try await fixture.beat(enrolled, chassisName: "ovn-c", uplinkReady: true)
            #expect(try await fixture.gatewayHosts() == [])
            #expect(try await fixture.current().warnings.contains { $0.contains("too old for a peered site") })

            let elsewhere = try await fixture.builder.createSite(
                name: "Elsewhere", organizationScope: try #require(fixture.site.organizationScope))
            for (name, capabilities, status) in [
                ("d", old, HTTPStatus.conflict),
                ("e", old + [AgentProtocolCompatibility.peeredSite], .ok),
            ] {
                _ = try await fixture.builder.registerAgent(
                    on: fixture.app, named: name, protocolCapabilities: capabilities, siteID: elsewhere.requireID())
                let agent = try #require(
                    try await Agent.query(on: fixture.app.db).filter(\.$name == name).first())
                try await Site.query(on: fixture.app.db).filter(\.$id == elsewhere.requireID())
                    .set(\.$networkControllerAgent.$id, to: nil).update()
                let join = try await fixture.send(
                    .POST, "agents/\(try agent.requireID())", body: String?.none)
                #expect(join.status == status, "\(join.body.string)")
            }
        }
    }

    @Test("A BGP site's hosts get its AS number, need an agent that can announce, and learn when addresses are missing")
    func bgpSite() async throws {
        try await withFixture { fixture in
            func set() async throws -> TestingHTTPResponse {
                try await fixture.set("203.0.113.1/24", type: .bgp, asNumber: 4_200_000_001)
            }
            let current = try await fixture.addAgent("a")
            let outdated = [AgentProtocolCompatibility.siteUplink, AgentProtocolCompatibility.peeredSite]
            _ = try await fixture.addAgent("b", capabilities: outdated)
            let refused = try await set()
            #expect(refused.status == .conflict)
            #expect(try refused.content.decode(ErrorBody.self).reason.contains("too old for a BGP site"))
            try await Agent.query(on: fixture.app.db).filter(\.$name == "b").delete()

            let response = try await set()
            #expect(response.status == .ok, "\(response.body.string)")
            let settings = try response.content.decode(SiteUplinkResponse.self)
            #expect(settings.type == .bgp && settings.asNumber == 4_200_000_001)
            #expect(settings.warnings == [SiteUplinkAddressService.routedSiteWarning])
            #expect(settings.staticRoutes.isEmpty)
            // Unlike at a LAN site, it may lie outside the gateway's subnet.
            #expect(try await fixture.setRange("198.51.100.16/28").status == .ok)
            #expect(try await fixture.current().warnings.isEmpty)

            let desired = try #require(try await fixture.desired(current))
            #expect(desired.uplinkType == .bgp && desired.optionalAsNumber == 4_200_000_001)
            #expect(desired.addressPools.values == ["198.51.100.16/28"])
            #expect(desired.optionalPeerSecret == nil && desired.optionalSharedAddress == nil)

            #expect(try await fixture.setRange(nil).status == .ok)
            #expect(try await fixture.set("203.0.113.1/24").status == .ok)
            #expect(try await fixture.current().asNumber == nil)
            #expect(try await fixture.desired(current)?.optionalAsNumber == nil)
        }
    }

    @Test("Settings that cannot work are refused, and only a site's managers see or change them")
    func validationAndAccess() async throws {
        try await withFixture { fixture in
            for (gateway, gateway6) in [
                (nil, nil), ("192.0.2.1", nil), ("192.0.2.0/24", nil), ("192.0.2.255/24", nil), ("192.0.2.1/31", nil),
                ("192.0.2.1/24", "2001:db8::/64"), ("192.0.2.1/24", "2001:db8::1"),
            ] as [(String?, String?)] {
                #expect(try await fixture.set(gateway, gateway6).status == .badRequest, "\(gateway ?? "none")")
            }
            #expect(try await fixture.set("192.0.2.1/24", type: nil).status == .badRequest)
            #expect(try await fixture.set("192.0.2.1/24", hosts: []).status == .badRequest)
            #expect(try await fixture.set("192.0.2.1/24", hosts: [UUID()]).status == .badRequest)
            for number in [nil, 0, 23456, 65535, 4_294_967_295, 4_294_967_296, -1] as [Int64?] {
                #expect(try await fixture.set("192.0.2.1/24", type: .bgp, asNumber: number).status == .badRequest)
            }
            #expect(try await fixture.set("192.0.2.1/24", asNumber: 64512).status == .badRequest)
            #expect(try await fixture.set(nil, type: nil, asNumber: 64512).status == .badRequest)
            for (gateway6, shared, shared6) in [
                (nil, nil, nil), (nil, "10.0.0.10/24", nil), ("2001:db8::1/64", "10.0.0.10", nil),
                (nil, "10.0.0.10", "2001:db8:1::10"), ("2001:db8::1/64", "10.0.0.10", "fe80::10"),
            ] as [(String?, String?, String?)] {
                let response = try await fixture.set(
                    "192.0.2.1/24", gateway6, type: .peered, shared: shared, shared6: shared6)
                #expect(response.status == .badRequest)
            }
            #expect(try await fixture.set("192.0.2.1/24", shared: "10.0.0.10").status == .badRequest)

            let set = try await fixture.set("192.0.2.1/24", token: fixture.memberToken)
            let read = try await fixture.send(.GET, "uplink", token: fixture.memberToken, body: String?.none)
            let managerRead = try await fixture.send(.GET, "uplink", body: String?.none)
            #expect([set.status, read.status, managerRead.status] == [.forbidden, .forbidden, .ok])
        }
    }
}
