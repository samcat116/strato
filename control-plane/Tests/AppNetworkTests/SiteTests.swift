import Fluent
import SQLKit
import StratoShared
import Testing
import Vapor
import VaporTesting

import AppTestSupport
@testable import App

/// Tests for sites (availability zones, issue #343): the sites API and its
/// topology-safety guards, site assignment at agent registration, the
/// scheduler's site hard constraint, and site-aware desired-state assembly
/// (network-controller authority and site-wide network scoping).
@Suite("Site Tests", .serialized, .postgresFixture)
final class SiteTests {

    private func withSiteTestApp(
        _ test: (Application, User, Project, String) async throws -> Void
    ) async throws {
        let app = try await Application.makeForTesting()

        do {
            try await configure(app)

            let builder = TestDataBuilder(db: app.db)
            // Site topology endpoints are system-admin only.
            let admin = try await builder.createUser(
                username: "siteadmin",
                email: "siteadmin@example.com",
                displayName: "Site Admin",
                isSystemAdmin: true
            )
            let org = try await builder.createOrganization(name: "Site Org")
            try await builder.addUserToOrganization(user: admin, organization: org, role: "admin")
            admin.currentOrganizationId = org.id
            try await admin.save(on: app.db)

            let project = try await builder.createProject(
                name: "Site Project",
                description: "Project for site tests",
                organization: org
            )
            let token = try await admin.generateAPIKey(on: app.db)

            try await test(app, admin, project, token)

        } catch {
            try await app.shutdownForTesting()
            throw error
        }

        try await app.shutdownForTesting()
    }

    @Test("Site handlers preserve lookup errors and use the shared forbidden reason")
    func resourceAuthorizationErrors() async throws {
        try await withSiteTestApp { app, admin, _, _ in
            let site = try await self.makeSite(app: app, name: "authorization-site")
            let siteID = try site.requireID()
            let outsider = try await TestDataBuilder(db: app.db).createUser(
                username: "site-outsider", email: "site-outsider@example.com")
            let cases: [(String, User?, HTTPStatus, String)] = [
                ("invalid", nil, .badRequest, "Invalid site ID"),
                (UUID().uuidString, nil, .unauthorized, "Not authenticated"),
                (UUID().uuidString, outsider, .notFound, "Site not found"),
                (siteID.uuidString, outsider, .forbidden, "Insufficient permissions for this operation"),
            ]
            // Call handlers directly so middleware cannot hide their own checks.
            for (rawID, user, status, reason) in cases {
                for operation in 0..<4 {
                    let req = Request(application: app, on: app.eventLoopGroup.any())
                    req.parameters.set("siteId", to: rawID)
                    if let user { req.auth.login(user) }
                    do {
                        switch operation {
                        case 0:
                            _ = try await SiteController().getSite(req: req)
                        case 1:
                            _ = try await SiteController().updateSite(req: req)
                        case 2:
                            _ = try await SiteController().deleteSite(req: req)
                        default:
                            _ = try await SiteController().assignAgent(req: req)
                        }
                        Issue.record("Expected site authorization error")
                    } catch let abort as any AbortError {
                        #expect(abort.status == status)
                        #expect(abort.reason == reason)
                    }
                }
            }
            let allowed = Request(application: app, on: app.eventLoopGroup.any())
            allowed.parameters.set("siteId", to: siteID.uuidString)
            allowed.auth.login(admin)
            _ = try await SiteController().getSite(req: allowed)
        }
    }

    private func registerAgent(
        app: Application, named name: String, siteID: UUID? = nil,
        protocolMajor: Int = Int(AgentProtocolCompatibility.major),
        networkCapability: NetworkCapability = .overlay
    ) async throws -> String {
        try await TestDataBuilder(db: app.db).registerAgent(
            on: app,
            named: name,
            networkCapability: networkCapability,
            protocolMajor: protocolMajor,
            siteID: siteID)
    }

    /// Backdates an agent's heartbeat, the state a node that crashed or is
    /// rebooting reaches. `registerAgent` stamps a fresh heartbeat, so this is
    /// how a test lands inside or past
    /// `SiteNetworkAuthority.controllerOfflineGrace` deterministically —
    /// without touching the environment the grace window is read from.
    @discardableResult
    private func backdateHeartbeat(
        app: Application, agentId: String, bySeconds seconds: TimeInterval
    ) async throws -> Agent {
        let agent = try #require(try await Agent.find(UUID(uuidString: agentId), on: app.db))
        agent.lastHeartbeat = Date().addingTimeInterval(-seconds)
        try await agent.save(on: app.db)
        return agent
    }

    /// Comfortably past `SiteNetworkAuthority.controllerOfflineGrace` at any
    /// plausible configured value the suite runs under.
    private var wellPastGrace: TimeInterval { SiteNetworkAuthority.controllerOfflineGrace + 600 }

    /// A site owned by the harness's organization, so the site↔agent same-org
    /// invariant holds for agents registered via `registerAgent`.
    private func makeSite(app: Application, name: String) async throws -> Site {
        let orgID = try #require(try await Organization.query(on: app.db).sort(\.$createdAt).first()?.id)
        let site = Site(name: name, organizationScope: .organization(orgID))
        try await site.save(on: app.db)
        return site
    }

    private func placeVM(
        app: Application, project: Project, named name: String, onAgent agentId: String,
        network: LogicalNetwork
    ) async throws {
        let builder = TestDataBuilder(db: app.db)
        let vm = try await builder.createVM(name: name, project: project)
        vm.hypervisorId = agentId
        try await vm.save(on: app.db)
        try await attachBootVolume(to: vm, on: agentId, using: app.db)
        let nic = VMNetworkInterface(
            vmID: vm.id!, logicalNetworkID: try network.requireID(),
            macAddress: MACAllocator.generateCandidate().description)
        try await nic.save(on: app.db)
    }

    /// The project's network of that name, created on first use. Nothing
    /// provisions one with a project (issue #765), and these tests only care
    /// that VMs share or don't share a network — not which one.
    private func network(
        app: Application, project: Project, named name: String = "default",
        subnet: String = "192.168.1.0/24", gateway: String = "192.168.1.1"
    ) async throws -> LogicalNetwork {
        if let existing = try await LogicalNetwork.query(on: app.db)
            .filter(\.$project.$id == project.requireID())
            .filter(\.$name == name)
            .first()
        {
            return existing
        }
        return try await TestDataBuilder(db: app.db).createNetwork(
            name: name, project: project, subnet: subnet, gateway: gateway)
    }

    // MARK: - Sites API

    @Test("Site CRUD round-trips and rejects duplicate names")
    func siteCRUD() async throws {
        try await withSiteTestApp { app, _, project, token in
            let orgId = project.$organization.id
            var siteId: UUID?
            try await app.test(.POST, "/api/sites") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(
                    CreateSiteRequest(
                        name: "dc-east", description: "rack 1",
                        organizationId: orgId, organizationalUnitId: nil))
            } afterResponse: { res in
                #expect(res.status == .ok)
                let site = try res.content.decode(SiteResponse.self)
                #expect(site.name == "dc-east")
                #expect(site.networkControllerAgentId == nil)
                #expect(site.organizationId == orgId)
                siteId = site.id
            }

            // A site without an owning scope is refused outright.
            try await app.test(.POST, "/api/sites") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(
                    CreateSiteRequest(
                        name: "dc-unowned", description: nil,
                        organizationId: nil, organizationalUnitId: nil))
            } afterResponse: { res in
                #expect(res.status == .badRequest)
            }

            try await app.test(.POST, "/api/sites") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(
                    CreateSiteRequest(
                        name: "dc-east", description: nil,
                        organizationId: orgId, organizationalUnitId: nil))
            } afterResponse: { res in
                #expect(res.status == .conflict)
            }

            try await app.test(.GET, "/api/sites/\(siteId!.uuidString)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .ok)
                let site = try res.content.decode(SiteResponse.self)
                #expect(site.id == siteId)
            }
        }
    }

    @Test("Site metadata round-trips; status stays put unless explicitly changed")
    func siteMetadataRoundTrips() async throws {
        try await withSiteTestApp { app, _, project, token in
            let orgId = project.$organization.id
            var siteId: UUID?

            // Create with a full metadata payload.
            try await app.test(.POST, "/api/sites") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(
                    CreateSiteRequest(
                        name: "meta-dc", description: "primary",
                        organizationId: orgId, organizationalUnitId: nil,
                        status: .draining, latitude: 38.9445, longitude: -77.4558,
                        locationLabel: "  Equinix DC1  ", regionCode: "us-east-1",
                        annotations: ["tier": "production", "provider": "equinix"]))
            } afterResponse: { res in
                #expect(res.status == .ok)
                let site = try res.content.decode(SiteResponse.self)
                #expect(site.status == .draining)
                #expect(site.latitude == 38.9445)
                #expect(site.longitude == -77.4558)
                // Location label is trimmed on the way in.
                #expect(site.locationLabel == "Equinix DC1")
                #expect(site.regionCode == "us-east-1")
                #expect(site.annotations == ["tier": "production", "provider": "equinix"])
                #expect(site.updatedAt != nil)
                siteId = site.id
            }
            let id = try #require(siteId)

            // A PUT that omits status leaves the lifecycle untouched, but
            // full-replaces the descriptive fields. Annotations stay too.
            try await app.test(.PUT, "/api/sites/\(id.uuidString)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(
                    UpdateSiteRequest(description: "primary", regionCode: "us-east-2"))
            } afterResponse: { res in
                #expect(res.status == .ok)
                let site = try res.content.decode(SiteResponse.self)
                #expect(site.status == .draining)  // unchanged
                #expect(site.regionCode == "us-east-2")
                #expect(site.latitude == nil)  // cleared by full-replace
                #expect(site.annotations == ["tier": "production", "provider": "equinix"])  // unchanged
            }

            // Sending status explicitly changes it.
            try await app.test(.PUT, "/api/sites/\(id.uuidString)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(UpdateSiteRequest(status: .active))
            } afterResponse: { res in
                #expect(res.status == .ok)
                let site = try res.content.decode(SiteResponse.self)
                #expect(site.status == .active)
            }
        }
    }

    @Test("Invalid site metadata is rejected")
    func siteMetadataValidation() async throws {
        try await withSiteTestApp { app, _, project, token in
            let orgId = project.$organization.id

            // Latitude out of range.
            try await app.test(.POST, "/api/sites") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(
                    CreateSiteRequest(
                        name: "bad-lat", organizationId: orgId, latitude: 91, longitude: 0))
            } afterResponse: { res in
                #expect(res.status == .badRequest)
            }

            // A lone coordinate (latitude without longitude).
            try await app.test(.POST, "/api/sites") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(
                    CreateSiteRequest(name: "lone-coord", organizationId: orgId, latitude: 10))
            } afterResponse: { res in
                #expect(res.status == .badRequest)
            }
        }
    }

    @Test("A stale membership cannot claim or supply topology authority")
    func movedControllerIsNotAuthoritative() async throws {
        try await withSiteTestApp { app, _, _, _ in
            let site = try await self.makeSite(app: app, name: "previous")
            let other = try await self.makeSite(app: app, name: "current")
            let id = try await self.registerAgent(app: app, named: "moved", siteID: other.id)
            let agent = try #require(try await Agent.find(UUID(uuidString: id), on: app.db))
            let siteID = try site.requireID()
            let instant = try await ClusterClock.read(on: app.db)
            let claimed = await SiteNetworkAuthority.designateIfUnset(
                agent: agent, siteID: siteID, at: instant, on: app.db, logger: app.logger)
            #expect(!claimed)
            site.$networkControllerAgent.id = agent.id
            let authority = try await SiteNetworkAuthority.resolve(forSite: site, on: app.db)
            guard case .unassigned = authority else {
                Issue.record("A controller outside the site cannot author its topology")
                return
            }
        }
    }

    @Test("Designating a network controller requires site membership")
    func controllerMustBeMember() async throws {
        try await withSiteTestApp { app, _, _, token in
            let site = try await self.makeSite(app: app, name: "dc-a")
            let outsiderSite = try await self.makeSite(app: app, name: "dc-a-outsider")
            let outsiderId = try await self.registerAgent(
                app: app, named: "outsider", siteID: try outsiderSite.requireID())

            try await app.test(.PUT, "/api/sites/\(site.id!.uuidString)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(
                    UpdateSiteRequest(description: nil, networkControllerAgentId: UUID(uuidString: outsiderId)))
            } afterResponse: { res in
                #expect(res.status == .badRequest)
            }

            // Once the agent is a member, designation succeeds.
            let memberId = try await self.registerAgent(app: app, named: "member", siteID: site.id)
            try await app.test(.PUT, "/api/sites/\(site.id!.uuidString)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(
                    UpdateSiteRequest(description: nil, networkControllerAgentId: UUID(uuidString: memberId)))
            } afterResponse: { res in
                #expect(res.status == .ok)
                let updated = try res.content.decode(SiteResponse.self)
                #expect(updated.networkControllerAgentId?.uuidString == memberId)
            }
        }
    }

    @Test("A controller the sync path won't honor cannot be designated")
    func controllerCapabilityValidation() async throws {
        try await withSiteTestApp { app, _, _, token in
            let site = try await self.makeSite(app: app, name: "dc-caps")

            // Non-overlay (user-mode/SLIRP) member: no OVN network service to
            // reconcile topology with.
            let slirpId = try await self.registerAgent(
                app: app, named: "slirp-node", siteID: site.id, networkCapability: .userMode)
            try await app.test(.PUT, "/api/sites/\(site.id!.uuidString)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(
                    UpdateSiteRequest(description: nil, networkControllerAgentId: UUID(uuidString: slirpId)))
            } afterResponse: { res in
                #expect(res.status == .badRequest)
            }
        }
    }

    @Test("A site's network controller cannot be deregistered while the site has other members")
    func controllerDeregistrationGuard() async throws {
        try await withSiteTestApp { app, _, _, token in
            let site = try await self.makeSite(app: app, name: "dc-dereg")
            let controllerId = try await self.registerAgent(app: app, named: "dereg-ctl", siteID: site.id)
            let peerId = try await self.registerAgent(app: app, named: "dereg-peer", siteID: site.id)
            site.$networkControllerAgent.id = UUID(uuidString: controllerId)
            try await site.save(on: app.db)

            // These successful deletions need acknowledged local ownership.
            // An unknown socket owner reports 202 after durable cleanup, which
            // AgentRevocationTests covers.
            for name in ["dereg-ctl", "dereg-peer"] {
                let key = AgentIdentity(trustDomain: PlatformTrustDomain.current, name: name).key
                #expect(await app.replicaBridge.recordRoute(agentKey: key))
                #expect(await app.coordination.agentRoute(agentKey: key) == app.replicaID)
            }

            // The controller reference has no FK, so deletion would leave the
            // site pointing at a vanished agent and reconciliation would stop
            // for the peer that is still there.
            try await app.test(.DELETE, "/api/agents/\(controllerId)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .conflict)
            }
            let survivor = try await Agent.find(UUID(uuidString: controllerId), on: app.db)
            #expect(survivor != nil)

            // Once it is the last member there is no topology left to author,
            // so it deregisters and gives its designation up — otherwise a
            // single-node site's auto-designated agent (issue #743) could
            // never be retired.
            try await app.test(.DELETE, "/api/agents/\(peerId)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .noContent)
            }
            try await app.test(.DELETE, "/api/agents/\(controllerId)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .noContent)
            }
            #expect(try await Agent.find(UUID(uuidString: controllerId), on: app.db) == nil)
            let emptied = try #require(try await Site.find(site.id, on: app.db))
            #expect(emptied.$networkControllerAgent.id == nil)
        }
    }

    @Test("A site with members or pinned networks refuses deletion")
    func deleteGuards() async throws {
        try await withSiteTestApp { app, _, _, token in
            let site = try await self.makeSite(app: app, name: "dc-b")
            _ = try await self.registerAgent(app: app, named: "occupant", siteID: site.id)

            try await app.test(.DELETE, "/api/sites/\(site.id!.uuidString)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .conflict)
            }
        }
    }

    @Test("Assigning an agent that controls another site is refused")
    func controllerMoveGuard() async throws {
        try await withSiteTestApp { app, _, _, token in
            let oldSite = try await self.makeSite(app: app, name: "dc-old")
            let newSite = try await self.makeSite(app: app, name: "dc-new")

            let controllerId = try await self.registerAgent(app: app, named: "moving-ctl", siteID: oldSite.id)
            oldSite.$networkControllerAgent.id = UUID(uuidString: controllerId)
            try await oldSite.save(on: app.db)

            // Moving the old site's controller would leave that site pointing
            // at a non-member and stop its network reconciliation.
            try await app.test(.POST, "/api/sites/\(newSite.id!.uuidString)/agents/\(controllerId)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .conflict)
            }
            let agent = try #require(try await Agent.find(UUID(uuidString: controllerId), on: app.db))
            #expect(agent.$site.id == oldSite.id)

            // A registration token targeting the new site must not move it
            // either — the assignment is ignored, not applied.
            _ = try await self.registerAgent(app: app, named: "moving-ctl", siteID: newSite.id)
            let after = try #require(try await Agent.find(UUID(uuidString: controllerId), on: app.db))
            #expect(after.$site.id == oldSite.id)
        }
    }

    @Test("An agent hosting VMs cannot change site (API and token paths)")
    func hostedVMMoveGuard() async throws {
        try await withSiteTestApp { app, _, project, token in
            let oldSite = try await self.makeSite(app: app, name: "dc-vm-old")
            let newSite = try await self.makeSite(app: app, name: "dc-vm-new")

            let agentId = try await self.registerAgent(app: app, named: "loaded", siteID: oldSite.id)
            try await self.placeVM(
                app: app, project: project, named: "resident-vm", onAgent: agentId,
                network: try await self.network(app: app, project: project))

            // Moving it would drop its VMs' networks out of the old site's
            // shared NB while the VMs keep running.
            try await app.test(.POST, "/api/sites/\(newSite.id!.uuidString)/agents/\(agentId)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .conflict)
            }

            // The token path refuses the same move (logged, not fatal).
            _ = try await self.registerAgent(app: app, named: "loaded", siteID: newSite.id)
            let agent = try #require(try await Agent.find(UUID(uuidString: agentId), on: app.db))
            #expect(agent.$site.id == oldSite.id)

            // Re-registering into the SAME site is a no-op, not a refusal.
            _ = try await self.registerAgent(app: app, named: "loaded", siteID: oldSite.id)
            let unchanged = try #require(try await Agent.find(UUID(uuidString: agentId), on: app.db))
            #expect(unchanged.$site.id == oldSite.id)
        }
    }

    @Test("Site listing is scoped: a user with no site access sees nothing")
    func sitesListScoped() async throws {
        try await withSiteTestApp { app, _, _, _ in
            _ = try await self.makeSite(app: app, name: "dc-scoped")

            let builder = TestDataBuilder(db: app.db)
            let user = try await builder.createUser(
                username: "plainuser", email: "plain@example.com",
                displayName: "Plain", isSystemAdmin: false)
            let token = try await user.generateAPIKey(on: app.db)

            // The user holds no binding anywhere, so site view resolves to
            // nothing — the list is empty rather than forbidden, since sites
            // are org-delegated now.
            try await app.test(.GET, "/api/sites") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .ok)
                let sites = try res.content.decode(PagedResponse<SiteResponse>.self).items
                #expect(sites.isEmpty)
            }
        }
    }

    @Test("organization_id narrows the site list, including for system admins")
    func sitesListFilteredByOrganization() async throws {
        try await withSiteTestApp { app, admin, _, token in
            let ownSite = try await self.makeSite(app: app, name: "dc-own")

            // A site in an organization the admin is not looking at.
            let builder = TestDataBuilder(db: app.db)
            let otherOrg = try await builder.createOrganization(name: "Other Org")
            let otherSite = Site(name: "dc-other", organizationScope: .organization(otherOrg.id!))
            try await otherSite.save(on: app.db)

            // Unfiltered, a system admin still sees the whole fleet.
            try await app.test(.GET, "/api/sites") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .ok)
                let sites = try res.content.decode(PagedResponse<SiteResponse>.self).items
                #expect(sites.count == 2)
            }

            // Filtered, the admin bypass must not widen the result back out.
            let orgID = try #require(admin.currentOrganizationId)
            try await app.test(.GET, "/api/sites?organization_id=\(orgID.uuidString)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .ok)
                let sites = try res.content.decode(PagedResponse<SiteResponse>.self).items
                let names = sites.map(\.name)
                #expect(names == [ownSite.name])
            }
        }
    }

    @Test("Filtering by an organization includes its OU-scoped sites")
    func sitesListFilterIncludesOUScoped() async throws {
        try await withSiteTestApp { app, admin, _, token in
            let orgID = try #require(admin.currentOrganizationId)
            let org = try #require(try await Organization.find(orgID, on: app.db))

            let builder = TestDataBuilder(db: app.db)
            let ou = try await builder.createOU(
                name: "Nested OU", description: "delegated capacity", organization: org)
            let ouSite = Site(name: "dc-ou", organizationScope: .organizationalUnit(ou.id!))
            try await ouSite.save(on: app.db)
            _ = try await self.makeSite(app: app, name: "dc-org")

            // An organization contains every scope rooted in it, so a site
            // delegated to one of its OUs is still the org's site.
            try await app.test(.GET, "/api/sites?organization_id=\(orgID.uuidString)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .ok)
                let sites = try res.content.decode(PagedResponse<SiteResponse>.self).items
                let names = Set(sites.map(\.name))
                #expect(names == Set(["dc-org", "dc-ou"]))
            }
        }
    }

    @Test("A malformed organization_id is rejected rather than silently ignored")
    func sitesListFilterRejectsMalformedOrganization() async throws {
        try await withSiteTestApp { app, _, _, token in
            _ = try await self.makeSite(app: app, name: "dc-guard")

            // Falling through to an unfiltered fleet is the failure this filter exists
            // to prevent, so a bad id must fail loudly.
            try await app.test(.GET, "/api/sites?organization_id=not-a-uuid") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .badRequest)
            }
        }
    }

    @Test("Filtering by an organization the caller can't view is forbidden")
    func sitesListFilterRequiresOrganizationAccess() async throws {
        try await withSiteTestApp { app, admin, _, _ in
            _ = try await self.makeSite(app: app, name: "dc-private")
            let orgID = try #require(admin.currentOrganizationId)

            let builder = TestDataBuilder(db: app.db)
            let outsider = try await builder.createUser(
                username: "outsider", email: "outsider@example.com",
                displayName: "Outsider", isSystemAdmin: false)
            let outsiderToken = try await outsider.generateAPIKey(on: app.db)

            // The outsider holds no binding on the organization, so the
            // org-scoped filter is refused.
            try await app.test(.GET, "/api/sites?organization_id=\(orgID.uuidString)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: outsiderToken)
            } afterResponse: { res in
                #expect(res.status == .forbidden)
            }
        }
    }

    // MARK: - Registration site assignment

    @Test("Registration assigns the token's site; re-registration without one preserves it")
    func registrationSiteAssignment() async throws {
        try await withSiteTestApp { app, _, _, _ in
            let site = try await self.makeSite(app: app, name: "dc-d")

            let agentId = try await self.registerAgent(app: app, named: "node-1", siteID: site.id)
            var agent = try #require(try await Agent.find(UUID(uuidString: agentId), on: app.db))
            #expect(agent.$site.id == site.id)

            let reconnect = AgentRegisterMessage(
                agentId: "node-1",
                hostname: "host-node-1",
                version: "1.0.0",
                resources: AgentResources(
                    totalCPU: 16, availableCPU: 16,
                    totalMemory: 1 << 34, availableMemory: 1 << 34,
                    totalDisk: 1 << 40, availableDisk: 1 << 40),
                hypervisors: [
                    HypervisorSupport(
                        type: .qemu, available: true, accelerated: true)
                ],
                networkCapability: .overlay)
            let organizationID = try #require(
                try await Organization.query(on: app.db).sort(\.$createdAt).first()?.id)
            _ = try await app.agentService.registerAgent(
                reconnect,
                agentName: "node-1",
                siteID: nil,
                organizationScope: .organization(organizationID))
            agent = try #require(try await Agent.find(UUID(uuidString: agentId), on: app.db))
            #expect(agent.$site.id == site.id)
        }
    }

    // MARK: - Scheduler site constraint

    private func makeSchedulable(
        id: String = UUID().uuidString, name: String, siteID: UUID = UUID(),
        supportsInterVMNetworking: Bool = true
    ) -> SchedulableAgent {
        SchedulableAgent(
            id: id, name: name,
            totalCPU: 16, availableCPU: 16,
            totalMemory: 1 << 34, availableMemory: 1 << 34,
            totalDisk: 1 << 40, availableDisk: 1 << 40,
            status: .online, runningVMCount: 0,
            supportedHypervisors: [.qemu],
            supportsInterVMNetworking: supportsInterVMNetworking,
            siteID: siteID
        )
    }

    @Test("Site requirement filters placement to the site's agents")
    func schedulerSiteFilter() throws {
        let siteA = UUID()
        let siteB = UUID()
        let inSite = makeSchedulable(name: "in-site", siteID: siteA)
        let elsewhere = makeSchedulable(name: "elsewhere", siteID: siteB)
        let otherSite = makeSchedulable(name: "other-site")

        let scheduler = SchedulerService(logger: Logger(label: "test"))
        let requirements = VMPlacementRequirements(
            cpu: 1, memory: 1 << 30, disk: 1 << 30, siteID: siteA)

        let selected = try scheduler.selectAgent(
            requirements: requirements, from: [elsewhere, otherSite, inSite])
        #expect(selected == inSite.id)
    }

    @Test("Site requirement with no member agents fails with the site error")
    func schedulerSiteUnsatisfied() {
        let scheduler = SchedulerService(logger: Logger(label: "test"))
        let requirements = VMPlacementRequirements(
            cpu: 1, memory: 1 << 30, disk: 1 << 30, siteID: UUID())

        #expect(throws: SchedulerError.self) {
            try scheduler.selectAgent(
                requirements: requirements,
                from: [self.makeSchedulable(name: "first"), self.makeSchedulable(name: "other", siteID: UUID())]
            )
        }
    }

    @Test("Site requirement excludes members without overlay networking")
    func schedulerSiteFilterExcludesNonOverlay() throws {
        let siteA = UUID()
        // A user-mode (SLIRP) member never attaches to the site's OVN fabric,
        // so a pinned-network VM placed there would have no site overlay.
        let slirpMember = makeSchedulable(
            name: "slirp-member", siteID: siteA, supportsInterVMNetworking: false)
        let overlayMember = makeSchedulable(name: "overlay-member", siteID: siteA)

        let scheduler = SchedulerService(logger: Logger(label: "test"))
        let requirements = VMPlacementRequirements(
            cpu: 1, memory: 1 << 30, disk: 1 << 30, siteID: siteA)

        let selected = try scheduler.selectAgent(
            requirements: requirements, from: [slirpMember, overlayMember])
        #expect(selected == overlayMember.id)

        #expect(throws: SchedulerError.self) {
            try scheduler.selectAgent(requirements: requirements, from: [slirpMember])
        }
    }

    @Test("A VM without a site requirement can use any site")
    func schedulerNoSiteRequirement() throws {
        let scheduler = SchedulerService(logger: Logger(label: "test"))
        let requirements = VMPlacementRequirements(cpu: 1, memory: 1 << 30, disk: 1 << 30)
        let agents = [makeSchedulable(name: "sited", siteID: UUID())]
        let selected = try scheduler.selectAgent(requirements: requirements, from: agents)
        #expect(selected == agents[0].id)
    }

    // MARK: - Site-aware desired-state assembly

    @Test("The site's network controller gets the whole site's networks, authoritative")
    func controllerAssembly() async throws {
        try await withSiteTestApp { app, _, project, _ in
            let site = try await self.makeSite(app: app, name: "dc-e")

            let controllerId = try await self.registerAgent(app: app, named: "ctl-agent", siteID: site.id)
            let peerId = try await self.registerAgent(app: app, named: "peer-agent", siteID: site.id)
            site.$networkControllerAgent.id = UUID(uuidString: controllerId)
            try await site.save(on: app.db)

            // One network referenced only by a VM on the peer, one pinned to
            // the site with no VMs at all.
            let peerNet = try await self.network(
                app: app, project: project, named: "peer-net", subnet: "10.30.0.0/24",
                gateway: "10.30.0.1")
            let pinnedNet = LogicalNetwork(
                name: "pinned-net", subnet: "10.31.0.0/24", gateway: "10.31.0.1",
                projectID: try project.requireID(), siteID: site.id!)
            try await pinnedNet.save(on: app.db)
            try await self.placeVM(
                app: app, project: project, named: "peer-vm", onAgent: peerId, network: peerNet)

            // Controller: authoritative, sees the peer's network and the
            // pinned-but-unused one — even with no VMs of its own.
            let controllerSync = try await app.desiredStateAssembler.assemble(agentId: controllerId)
            #expect(controllerSync.networksAuthoritative)
            let names = Set(controllerSync.networks.values.map(\.name))
            #expect(names.contains("peer-net"))
            #expect(names.contains("pinned-net"))

            // Peer: hosts the VM (so the VM itself syncs to it), but topology
            // belongs to the controller.
            let peerSync = try await app.desiredStateAssembler.assemble(agentId: peerId)
            #expect(!peerSync.networksAuthoritative)
            #expect(peerSync.networks.values.isEmpty)
            #expect(peerSync.vms.values.count == 1)
        }
    }

    // MARK: - Network controller epoch (STR-378)

    private func controllerEpoch(of site: Site, on db: any Database) async throws -> Int64 {
        try #require(try await Site.find(site.requireID(), on: db)?.networkControllerEpoch)
    }

    private func designate(
        _ agentId: String?, on site: Site, app: Application, token: String, description: String? = nil
    ) async throws {
        try await app.test(.PUT, "/api/sites/\(try site.requireID().uuidString)") { req in
            req.headers.bearerAuthorization = BearerAuthorization(token: token)
            try req.content.encode(
                UpdateSiteRequest(
                    description: description, networkControllerAgentId: agentId.flatMap(UUID.init(uuidString:))))
        } afterResponse: { res in
            #expect(res.status == .ok)
        }
    }

    @Test("Every change of network controller advances the site's epoch, and nothing else does")
    func controllerChangesAdvanceEpoch() async throws {
        try await withSiteTestApp { app, _, _, token in
            let site = try await self.makeSite(app: app, name: "dc-epoch")
            let created = try await self.controllerEpoch(of: site, on: app.db)
            #expect(created > 0)

            // Auto-designation at registration is a change of controller too.
            let a = try await self.registerAgent(app: app, named: "epoch-a", siteID: site.id)
            let b = try await self.registerAgent(app: app, named: "epoch-b", siteID: site.id)
            let underA = try await self.controllerEpoch(of: site, on: app.db)
            #expect(underA > created)

            // Re-saving the same controller is not a new tenure.
            try await self.designate(a, on: site, app: app, token: token, description: "renamed")
            #expect(try await self.controllerEpoch(of: site, on: app.db) == underA)

            try await self.designate(b, on: site, app: app, token: token)
            let underB = try await self.controllerEpoch(of: site, on: app.db)
            #expect(underB > underA)

            try await self.designate(nil, on: site, app: app, token: token)
            let unassigned = try await self.controllerEpoch(of: site, on: app.db)
            #expect(unassigned > underB)

            // Handing it back to A is a new tenure with a larger epoch, so
            // A's old epoch cannot be mistaken for the current one.
            try await self.designate(a, on: site, app: app, token: token)
            #expect(try await self.controllerEpoch(of: site, on: app.db) > unassigned)
        }
    }

    @Test("The site's epoch cannot be lowered")
    func epochIsMonotonic() async throws {
        try await withSiteTestApp { app, _, _, _ in
            let site = try await self.makeSite(app: app, name: "dc-epoch-floor")
            let epoch = try await self.controllerEpoch(of: site, on: app.db)
            let sql = try #require(app.db as? any SQLDatabase)
            try await sql.raw(
                "UPDATE sites SET network_controller_epoch = 1, description = 'x' WHERE id = \(bind: try site.requireID())"
            ).run()
            #expect(try await self.controllerEpoch(of: site, on: app.db) == epoch)
        }
    }

    /// Epochs come from one sequence, not a per-site counter: a site deleted
    /// and recreated against the same northbound database must still outrank
    /// the last epoch its predecessor left there.
    @Test("A new site starts above every epoch an earlier site reached")
    func newSiteOutranksEarlierSites() async throws {
        try await withSiteTestApp { app, _, _, _ in
            let earlier = try await self.makeSite(app: app, name: "dc-earlier")
            _ = try await self.registerAgent(app: app, named: "earlier-a", siteID: earlier.id)
            let earlierEpoch = try await self.controllerEpoch(of: earlier, on: app.db)

            let later = try await self.makeSite(app: app, name: "dc-later")
            #expect(try await self.controllerEpoch(of: later, on: app.db) > earlierEpoch)
        }
    }

    @Test("Only the controller's sync carries the epoch, and it is its own tenure's")
    func syncCarriesControllerEpoch() async throws {
        try await withSiteTestApp { app, _, _, token in
            let site = try await self.makeSite(app: app, name: "dc-epoch-sync")
            let a = try await self.registerAgent(app: app, named: "sync-a", siteID: site.id)
            let b = try await self.registerAgent(app: app, named: "sync-b", siteID: site.id)

            let underA = try await self.controllerEpoch(of: site, on: app.db)
            let aSync = try await app.desiredStateAssembler.assemble(agentId: a)
            #expect(aSync.networksAuthoritative)
            #expect(aSync.optionalNetworkControllerEpoch == UInt64(underA))
            #expect(try await app.desiredStateAssembler.assemble(agentId: b).optionalNetworkControllerEpoch == nil)

            try await self.designate(b, on: site, app: app, token: token)
            let underB = try await self.controllerEpoch(of: site, on: app.db)
            let bSync = try await app.desiredStateAssembler.assemble(agentId: b)
            #expect(bSync.networksAuthoritative)
            #expect(bSync.optionalNetworkControllerEpoch == UInt64(underB))
            #expect(try #require(bSync.optionalNetworkControllerEpoch) > UInt64(underA))

            let aAfter = try await app.desiredStateAssembler.assemble(agentId: a)
            #expect(!aAfter.networksAuthoritative)
            #expect(aAfter.optionalNetworkControllerEpoch == nil)
        }
    }

    @Test("A moved host is told whether it may take over its old site's OVN database")
    func moveSaysWhetherOldSiteIsVacated() async throws {
        try await withSiteTestApp { app, _, _, token in
            let old = try await self.makeSite(app: app, name: "dc-old")
            let new = try await self.makeSite(app: app, name: "dc-new")
            let (oldID, newID) = (try old.requireID(), try new.requireID())
            let staying = try await self.registerAgent(app: app, named: "staying", siteID: oldID)
            let moving = try await self.registerAgent(app: app, named: "moving", siteID: oldID)

            func sync(_ agentID: String) async throws -> DesiredStateMessage {
                try await app.desiredStateAssembler.assemble(agentId: agentID)
            }
            func report(databaseOf site: UUID?, by agentID: String) async throws {
                let agent = try #require(try await Agent.find(UUID(uuidString: agentID), on: app.db))
                try await app.agentService.updateAgentHeartbeat(
                    AgentHeartbeatMessage(
                        agentId: agentID, resources: agent.resources,
                        dependencyObservations: agent.dependencyObservations, networkDatabaseSiteId: site),
                    fromAgentKey: agent.identity.key)
            }
            func move(_ agentID: String, to site: UUID) async throws {
                try await app.test(.POST, "/api/sites/\(site.uuidString)/agents/\(agentID)") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: token)
                } afterResponse: { res in
                    #expect(res.status == .ok)
                }
            }

            for host in [staying, moving] { try await report(databaseOf: oldID, by: host) }
            let atOld = try await sync(staying)
            #expect(atOld.optionalNetworkSiteID == oldID.uuidString)
            #expect(atOld.optionalVacatedNetworkSiteID == nil)
            #expect(try await sync(moving).optionalNetworkSiteID == nil, "It isn't the controller")

            // The old site still has a host, so its database is not to be taken.
            try await move(moving, to: newID)
            let shared = try await sync(moving)
            #expect(shared.networksAuthoritative)
            #expect(shared.optionalNetworkSiteID == newID.uuidString)
            #expect(shared.optionalVacatedNetworkSiteID == nil)

            // Without the last host, nobody at the old site uses it anymore. A
            // heartbeat that names no site changes nothing.
            try await self.designate(nil, on: old, app: app, token: token)
            try await move(staying, to: newID)
            try await report(databaseOf: nil, by: moving)
            #expect(try await sync(moving).optionalVacatedNetworkSiteID == oldID.uuidString)
            #expect(try await sync(staying).optionalVacatedNetworkSiteID == nil, "It isn't the controller")

            try await report(databaseOf: newID, by: moving)
            #expect(try await sync(moving).optionalVacatedNetworkSiteID == nil)
        }
    }

    @Test("A site with no designated controller gives no agent authority")
    func noControllerAssembly() async throws {
        try await withSiteTestApp { app, _, project, _ in
            let site = try await self.makeSite(app: app, name: "dc-f")
            let agentId = try await self.registerAgent(app: app, named: "lone-agent", siteID: site.id)
            // Registration designates the first eligible member (issue #743);
            // clear it to exercise the undesignated state, which an operator
            // can still reach with a `PUT /api/sites/:id` that omits the field.
            site.$networkControllerAgent.id = nil
            try await site.save(on: app.db)
            try await self.placeVM(
                app: app, project: project, named: "lone-vm", onAgent: agentId,
                network: try await self.network(app: app, project: project))

            let sync = try await app.desiredStateAssembler.assemble(agentId: agentId)
            #expect(!sync.networksAuthoritative)
            #expect(sync.networks.values.isEmpty)
            // The VM still syncs — only topology is withheld.
            #expect(sync.vms.values.count == 1)
        }
    }

    // MARK: - Automatic controller designation (issue #743)

    @Test("The first topology-capable node to join a site becomes its controller")
    func firstMemberBecomesController() async throws {
        try await withSiteTestApp { app, _, _, _ in
            let site = try await self.makeSite(app: app, name: "dc-auto")
            let siteID = try #require(site.id)
            let firstId = try await self.registerAgent(app: app, named: "auto-first", siteID: siteID)

            var reloaded = try #require(try await Site.find(siteID, on: app.db))
            #expect(reloaded.$networkControllerAgent.id?.uuidString == firstId)

            // A second member joining changes nothing: an existing
            // designation is never displaced.
            _ = try await self.registerAgent(app: app, named: "auto-second", siteID: siteID)
            reloaded = try #require(try await Site.find(siteID, on: app.db))
            #expect(reloaded.$networkControllerAgent.id?.uuidString == firstId)

            // Nor does the controller itself re-registering after a restart.
            _ = try await self.registerAgent(app: app, named: "auto-first", siteID: siteID)
            reloaded = try #require(try await Site.find(siteID, on: app.db))
            #expect(reloaded.$networkControllerAgent.id?.uuidString == firstId)
        }
    }

    @Test("A node the sync path would ignore is never auto-designated")
    func ineligibleMembersAreNotDesignated() async throws {
        try await withSiteTestApp { app, _, _, _ in
            let site = try await self.makeSite(app: app, name: "dc-auto-caps")
            let siteID = try #require(site.id)

            // User-mode (SLIRP): no OVN network service to reconcile topology
            // with.
            _ = try await self.registerAgent(
                app: app, named: "auto-slirp", siteID: siteID, networkCapability: .userMode)
            var reloaded = try #require(try await Site.find(siteID, on: app.db))
            #expect(reloaded.$networkControllerAgent.id == nil)

            // An overlay member enrolled later takes the job.
            let overlayId = try await self.registerAgent(
                app: app, named: "auto-overlay", siteID: siteID)
            reloaded = try #require(try await Site.find(siteID, on: app.db))
            #expect(reloaded.$networkControllerAgent.id?.uuidString == overlayId)
        }
    }

    @Test("A site with a network without IPv4 keeps outdated agents from running it")
    func outdatedAgentsAndIPv6OnlyNetworks() async throws {
        try await withSiteTestApp { app, _, project, token in
            let builder = TestDataBuilder(db: app.db)
            let site = try await self.makeSite(app: app, name: "dc-six")
            let siteID = try site.requireID()
            let network = LogicalNetwork(
                name: "six", subnet: nil, gateway: nil, subnet6: "fd00:66::/64", gateway6: "fd00:66::1",
                projectID: try project.requireID(), siteID: siteID)
            network.routerMAC = "02:06:00:00:00:01"
            try await network.save(on: app.db)
            let current = [AgentProtocolCompatibility.ipv6OnlyNetworks]
            func controller() async throws -> String? {
                try await Site.find(siteID, on: app.db)?.$networkControllerAgent.id?.uuidString
            }
            func designate(_ agentID: String) async throws -> TestingHTTPResponse {
                try await app.sendRequest(
                    .PUT, "/api/sites/\(siteID.uuidString)",
                    headers: ["Authorization": "Bearer \(token)", "Content-Type": "application/json"],
                    body: ByteBuffer(string: #"{"networkControllerAgentId": "\#(agentID)"}"#))
            }

            // An outdated agent joins first and doesn't become the controller.
            let old = try await builder.registerAgent(on: app, named: "old-host", siteID: siteID)
            #expect(try await controller() == nil)
            let refused = try await designate(old)
            #expect(refused.status == .conflict)
            #expect(refused.body.string.contains("old-host"))

            // It gets no VM on the network either, also when it is the only host.
            let vm = try await builder.createVM(name: "six-vm", project: project)
            try await attachBootVolume(to: vm, on: nil, using: app.db)
            try await VMNetworkInterface(
                vmID: try vm.requireID(), logicalNetworkID: try network.requireID(),
                macAddress: MACAllocator.generateCandidate().description
            ).save(on: app.db)
            await #expect {
                try await app.workloadPlacement.createVM(vm: vm, db: app.db)
            } throws: { "\($0)".contains("too old for networks created without IPv4") }

            let new = try await builder.registerAgent(
                on: app, named: "new-host", protocolCapabilities: current, siteID: siteID)
            #expect(try await controller() == new)
            try await app.workloadPlacement.createVM(vm: vm, db: app.db)
            #expect(try await VM.find(vm.id, on: app.db)?.hypervisorId == new)

            // Neither changes when the network gets IPv4: an outdated agent
            // would give its router another MAC address.
            network.subnet = "10.66.0.0/24"
            network.gateway = "10.66.0.1"
            try await network.save(on: app.db)
            #expect(try await designate(old).status == .conflict)

            // An outdated agent can't move here from another site.
            let elsewhere = try await self.makeSite(app: app, name: "dc-four").requireID()
            _ = try await builder.registerAgent(on: app, named: "other-controller", siteID: elsewhere)
            let mover = try await builder.registerAgent(on: app, named: "mover", siteID: elsewhere)
            try await app.test(.POST, "/api/sites/\(siteID.uuidString)/agents/\(mover)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .conflict)
                #expect(res.body.string.contains("mover"))
            }
            _ = try await builder.registerAgent(on: app, named: "mover", siteID: siteID)
            #expect(try await Agent.find(UUID(uuidString: mover), on: app.db)?.$site.id == elsewhere)

            // A controller that goes back to an older agent gives up the job
            // once another host can take it.
            _ = try await builder.registerAgent(on: app, named: "new-host", siteID: siteID)
            #expect(try await controller() == new)
            _ = try await builder.registerAgent(
                on: app, named: "old-host", protocolCapabilities: current, siteID: siteID)
            _ = try await builder.registerAgent(on: app, named: "new-host", siteID: siteID)
            #expect(try await controller() == old)
        }
    }

    @Test("Assigning the first agent through the sites API designates it too")
    func assignEndpointDesignatesController() async throws {
        try await withSiteTestApp { app, _, _, token in
            let site = try await self.makeSite(app: app, name: "dc-assign")
            let siteID = try #require(site.id)
            let sourceSite = try await self.makeSite(app: app, name: "dc-source")
            _ = try await self.registerAgent(
                app: app, named: "source-controller", siteID: try sourceSite.requireID())
            let agentId = try await self.registerAgent(
                app: app, named: "assign-node", siteID: try sourceSite.requireID())

            try await app.test(.POST, "/api/sites/\(siteID.uuidString)/agents/\(agentId)") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .ok)
            }

            let reloaded = try #require(try await Site.find(siteID, on: app.db))
            #expect(reloaded.$networkControllerAgent.id?.uuidString == agentId)
        }
    }

    // MARK: - Loud preconditions when a site has no controller (issue #743)

    @Test("Starting a VM in a controllerless site is refused, not accepted and stalled")
    func startRefusedWithoutController() async throws {
        try await withSiteTestApp { app, _, project, token in
            let site = try await self.makeSite(app: app, name: "dc-start-guard")
            let siteID = try #require(site.id)
            let agentId = try await self.registerAgent(app: app, named: "start-guard-node", siteID: siteID)
            // Undo the automatic designation: this is the state an operator
            // reaches by clearing the field on a `PUT /api/sites/:id`.
            site.$networkControllerAgent.id = nil
            try await site.save(on: app.db)

            try await self.placeVM(
                app: app, project: project, named: "stalled-vm", onAgent: agentId,
                network: try await self.network(app: app, project: project))
            let vm = try #require(try await VM.query(on: app.db).filter(\.$name == "stalled-vm").first())
            let vmID = try #require(vm.id)

            try await app.test(.POST, "/api/vms/\(vmID.uuidString)/start") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .conflict)
                #expect(res.body.string.contains("no network controller"))
            }

            // Designating one makes the same boot acceptable.
            site.$networkControllerAgent.id = UUID(uuidString: agentId)
            try await site.save(on: app.db)
            try await app.test(.POST, "/api/vms/\(vmID.uuidString)/start") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .accepted)
            }
        }
    }

    @Test("Pinning a network to a populated site with no controller is refused")
    func networkPinRefusedWithoutController() async throws {
        try await withSiteTestApp { app, _, project, token in
            let site = try await self.makeSite(app: app, name: "dc-pin-guard")
            let siteID = try #require(site.id)

            struct Body: Content {
                let name: String
                let subnet: String
                let projectId: UUID?
                let siteId: UUID?
            }

            // An empty site is fine: pre-provisioning a network for capacity
            // that hasn't been enrolled yet is legitimate, and the first node
            // to join becomes the controller.
            try await app.test(.POST, "/api/networks") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(
                    Body(
                        name: "pre-provisioned-net", subnet: "10.60.0.0/24", projectId: project.id,
                        siteId: siteID))
            } afterResponse: { res in
                #expect(res.status == .ok)
            }

            // A site that has members but designates none of them realizes no
            // topology at all, so a network pinned there would be created and
            // reconciled nowhere.
            _ = try await self.registerAgent(app: app, named: "pin-guard-node", siteID: siteID)
            site.$networkControllerAgent.id = nil
            try await site.save(on: app.db)

            try await app.test(.POST, "/api/networks") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(
                    Body(
                        name: "orphaned-net", subnet: "10.61.0.0/24", projectId: project.id,
                        siteId: siteID))
            } afterResponse: { res in
                #expect(res.status == .conflict)
                #expect(res.body.string.contains("no network controller"))
            }
        }
    }

    @Test("Placement onto a controllerless site fails the operation instead of hanging")
    func placementRefusedWithoutController() async throws {
        try await withSiteTestApp { app, _, project, _ in
            let site = try await self.makeSite(app: app, name: "dc-place-guard")
            let siteID = try #require(site.id)
            let agentId = try await self.registerAgent(app: app, named: "place-guard-node", siteID: siteID)
            site.$networkControllerAgent.id = nil
            try await site.save(on: app.db)

            // A network pinned to the site confines placement to its agents,
            // so the scheduler can only land on the controllerless host.
            let builder = TestDataBuilder(db: app.db)
            let pinned = try await builder.createNetwork(
                name: "place-guard-net", project: project, subnet: "10.62.0.0/24",
                gateway: "10.62.0.1", site: site)
            let vm = try await builder.createVM(name: "unplaceable-vm", project: project)
            try await attachBootVolume(to: vm, on: nil, using: app.db)
            let nic = VMNetworkInterface(
                vmID: try vm.requireID(), logicalNetworkID: try pinned.requireID(),
                macAddress: MACAllocator.generateCandidate().description)
            try await nic.save(on: app.db)

            await #expect(throws: AgentServiceError.self) {
                try await app.workloadPlacement.createVM(vm: vm, db: app.db)
            }
            let unplaced = try #require(try await VM.find(vm.id, on: app.db))
            #expect(unplaced.hypervisorId == nil)

            // With a controller designated the same placement succeeds.
            site.$networkControllerAgent.id = UUID(uuidString: agentId)
            try await site.save(on: app.db)
            try await app.workloadPlacement.createVM(vm: vm, db: app.db)
            let placed = try #require(try await VM.find(vm.id, on: app.db))
            #expect(placed.hypervisorId == agentId)
        }
    }

    // MARK: - Controller liveness and capability regression (issue #833)

    @Test("resolve reports a controller that is offline past the grace window")
    func resolveOfflineController() async throws {
        try await withSiteTestApp { app, _, _, _ in
            let site = try await self.makeSite(app: app, name: "dc-liveness")
            let siteID = try #require(site.id)
            let controllerId = try await self.registerAgent(
                app: app, named: "live-ctl", siteID: siteID)
            let peerId = try await self.registerAgent(app: app, named: "live-peer", siteID: siteID)
            let peer = try #require(try await Agent.find(UUID(uuidString: peerId), on: app.db))

            // Healthy to begin with: registration designated the first member.
            let healthy = try await SiteNetworkAuthority.resolve(forAgent: peer, on: app.db)
            guard case .controller(let designated) = healthy else {
                Issue.record("expected .controller, got \(healthy)")
                return
            }
            #expect(designated.id?.uuidString == controllerId)

            // A blip inside the grace window keeps converging: syncs are
            // level-triggered, so refusing here would be worse than waiting.
            try await self.backdateHeartbeat(
                app: app, agentId: controllerId,
                bySeconds: SiteNetworkAuthority.controllerOfflineGrace / 2)
            let blip = try await SiteNetworkAuthority.resolve(forAgent: peer, on: app.db)
            guard case .controller = blip else {
                Issue.record("a controller inside the grace window must still resolve, got \(blip)")
                return
            }

            // Past it, the peer's workloads would park forever.
            try await self.backdateHeartbeat(
                app: app, agentId: controllerId, bySeconds: self.wellPastGrace)
            let gone = try await SiteNetworkAuthority.resolve(forAgent: peer, on: app.db)
            guard case .controllerUnavailable(_, let offline, let fault) = gone else {
                Issue.record("expected .controllerUnavailable, got \(gone)")
                return
            }
            #expect(offline.id?.uuidString == controllerId)
            guard case .offline = fault else {
                Issue.record("expected an offline fault, got \(fault)")
                return
            }
        }
    }

    @Test("resolve rejects a controller with a legacy future heartbeat")
    func resolveFutureHeartbeatController() async throws {
        try await withSiteTestApp { app, _, _, _ in
            let site = try await self.makeSite(app: app, name: "dc-future-heartbeat")
            let siteID = try #require(site.id)
            let controllerId = try await self.registerAgent(
                app: app, named: "future-ctl", siteID: siteID)
            let databaseNow = try await ClusterClock.read(on: app.db)
            let controller = try #require(
                try await Agent.find(UUID(uuidString: controllerId), on: app.db))
            controller.lastHeartbeat = databaseNow.date.addingTimeInterval(120)

            let fault = SiteNetworkAuthority.controllerFault(controller, at: databaseNow)
            #expect(fault == .offline(staleFor: nil))
        }
    }

    @Test("resolve re-applies the designation bar to a standing controller")
    func resolveRegressedController() async throws {
        try await withSiteTestApp { app, _, _, _ in
            for (name, capability, version, expected) in [
                (
                    "slirp", NetworkCapability.userMode, Int(AgentProtocolCompatibility.major),
                    SiteNetworkAuthority.ControllerFault.noOverlayNetworking
                )
            ] as [(String, NetworkCapability, Int, SiteNetworkAuthority.ControllerFault)] {
                let site = try await self.makeSite(app: app, name: "dc-regress-\(name)")
                let siteID = try #require(site.id)
                // Designated while healthy, then re-registered with the
                // regression — the state an agent reaches by coming back on a
                // different config or a rolled-back binary.
                let controllerId = try await self.registerAgent(
                    app: app, named: "regress-ctl-\(name)", siteID: siteID)
                let peerId = try await self.registerAgent(
                    app: app, named: "regress-peer-\(name)", siteID: siteID)
                _ = try await self.registerAgent(
                    app: app, named: "regress-ctl-\(name)", siteID: siteID,
                    protocolMajor: version, networkCapability: capability)
                // Re-validation hands the job to an eligible peer, so pin the
                // regressed agent back to isolate what `resolve` reports.
                let reloaded = try #require(try await Site.find(siteID, on: app.db))
                reloaded.$networkControllerAgent.id = UUID(uuidString: controllerId)
                try await reloaded.save(on: app.db)

                let peer = try #require(try await Agent.find(UUID(uuidString: peerId), on: app.db))
                let authority = try await SiteNetworkAuthority.resolve(forAgent: peer, on: app.db)
                guard case .controllerUnavailable(_, _, let fault) = authority else {
                    Issue.record("expected .controllerUnavailable for \(name), got \(authority)")
                    continue
                }
                #expect(fault == expected)
            }
        }
    }

    @Test("An offline controller changes nothing about assembly")
    func offlineControllerAssemblyUnchanged() async throws {
        try await withSiteTestApp { app, _, project, _ in
            // The fix belongs at the precondition and reporting layers: a peer
            // must keep getting `networks: [], authoritative: false`, because
            // letting it author topology behind a dead controller's back is the
            // dual-writer failure the single-author rule exists to prevent.
            let site = try await self.makeSite(app: app, name: "dc-assembly-offline")
            let siteID = try #require(site.id)
            let controllerId = try await self.registerAgent(
                app: app, named: "asm-ctl", siteID: siteID)
            let peerId = try await self.registerAgent(app: app, named: "asm-peer", siteID: siteID)
            try await self.placeVM(
                app: app, project: project, named: "asm-vm", onAgent: peerId,
                network: try await self.network(app: app, project: project))
            try await self.backdateHeartbeat(
                app: app, agentId: controllerId, bySeconds: self.wellPastGrace)

            let peerSync = try await app.desiredStateAssembler.assemble(agentId: peerId)
            #expect(!peerSync.networksAuthoritative)
            #expect(peerSync.networks.values.isEmpty)
            #expect(peerSync.vms.values.count == 1)

            // And the controller still gets its authoritative view, so it
            // converges the moment it comes back.
            let controllerSync = try await app.desiredStateAssembler.assemble(agentId: controllerId)
            #expect(controllerSync.networksAuthoritative)
        }
    }

    @Test("An offline controller refuses new work on its peers instead of stalling it")
    func offlineControllerRefusesPeerWork() async throws {
        try await withSiteTestApp { app, _, project, token in
            let site = try await self.makeSite(app: app, name: "dc-offline-guard")
            let siteID = try #require(site.id)
            let controllerId = try await self.registerAgent(
                app: app, named: "guard-ctl", siteID: siteID)
            let peerId = try await self.registerAgent(app: app, named: "guard-peer", siteID: siteID)
            try await self.backdateHeartbeat(
                app: app, agentId: controllerId, bySeconds: self.wellPastGrace)

            // Boot of an already-placed VM on the healthy peer.
            try await self.placeVM(
                app: app, project: project, named: "guard-vm", onAgent: peerId,
                network: try await self.network(app: app, project: project))
            let vm = try #require(try await VM.query(on: app.db).filter(\.$name == "guard-vm").first())
            try await app.test(.POST, "/api/vms/\(try vm.requireID().uuidString)/start") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .conflict)
                #expect(res.body.string.contains("guard-ctl"))
                #expect(res.body.string.contains("is offline"))
            }

            // Pinning a network to the site.
            struct Body: Content {
                let name: String
                let subnet: String
                let projectId: UUID?
                let siteId: UUID?
            }
            try await app.test(.POST, "/api/networks") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
                try req.content.encode(
                    Body(
                        name: "guard-net", subnet: "10.63.0.0/24", projectId: project.id,
                        siteId: siteID))
            } afterResponse: { res in
                #expect(res.status == .conflict)
                #expect(res.body.string.contains("guard-ctl"))
            }

            // Placement of a new VM onto the site.
            let builder = TestDataBuilder(db: app.db)
            let pinned = try await builder.createNetwork(
                name: "guard-pinned-net", project: project, subnet: "10.64.0.0/24",
                gateway: "10.64.0.1", site: site)
            let pending = try await builder.createVM(name: "guard-unplaceable", project: project)
            // Exercise peer placement deterministically. The controller itself is
            // intentionally allowed to queue work while offline, so selecting it
            // would test the separate single-node exception below.
            let pool = try await StoragePool.defaultPool(on: app.db)
            pool.memberAgentIds = [peerId]
            try await pool.save(on: app.db)
            try await attachBootVolume(to: pending, on: nil, using: app.db)
            try await VMNetworkInterface(
                vmID: try pending.requireID(), logicalNetworkID: try pinned.requireID(),
                macAddress: MACAllocator.generateCandidate().description
            ).save(on: app.db)
            await #expect(throws: AgentServiceError.self) {
                try await app.workloadPlacement.createVM(vm: pending, db: app.db)
            }

            // A fresh heartbeat from the controller unblocks all of it.
            try await self.backdateHeartbeat(app: app, agentId: controllerId, bySeconds: 0)
            try await app.workloadPlacement.createVM(vm: pending, db: app.db)
            #expect(try await VM.find(pending.id, on: app.db)?.hypervisorId != nil)
        }
    }

    @Test("A single-node site still accepts a boot while its own node is down")
    func offlineSelfControllerIsNotRefused() async throws {
        try await withSiteTestApp { app, _, project, token in
            // The workload and its topology author are the same node here, so
            // the boot is simply waiting on that node to come back — which is
            // what desired state is for. Refusing would turn every reboot of a
            // single-node deployment into a wall of 409s.
            let site = try await self.makeSite(app: app, name: "dc-solo")
            let siteID = try #require(site.id)
            let agentId = try await self.registerAgent(app: app, named: "solo-node", siteID: siteID)
            let designated = try #require(try await Site.find(siteID, on: app.db))
            #expect(designated.$networkControllerAgent.id?.uuidString == agentId)

            try await self.placeVM(
                app: app, project: project, named: "solo-vm", onAgent: agentId,
                network: try await self.network(app: app, project: project))
            try await self.backdateHeartbeat(
                app: app, agentId: agentId, bySeconds: self.wellPastGrace)

            let vm = try #require(try await VM.query(on: app.db).filter(\.$name == "solo-vm").first())
            try await app.test(.POST, "/api/vms/\(try vm.requireID().uuidString)/start") { req in
                req.headers.bearerAuthorization = BearerAuthorization(token: token)
            } afterResponse: { res in
                #expect(res.status == .accepted)
            }
        }
    }

    @Test("A controller re-registering unable to author hands the job to an eligible peer")
    func regressedControllerHandsOverWhenItCan() async throws {
        try await withSiteTestApp { app, _, _, _ in
            let site = try await self.makeSite(app: app, name: "dc-handover")
            let siteID = try #require(site.id)
            let controllerId = try await self.registerAgent(
                app: app, named: "handover-ctl", siteID: siteID)
            let peerId = try await self.registerAgent(
                app: app, named: "handover-peer", siteID: siteID)
            #expect(try await Site.find(siteID, on: app.db)?.$networkControllerAgent.id?.uuidString == controllerId)

            // Comes back in user-mode: it has no OVN service to reconcile with.
            _ = try await self.registerAgent(
                app: app, named: "handover-ctl", siteID: siteID, networkCapability: .userMode)
            #expect(try await Site.find(siteID, on: app.db)?.$networkControllerAgent.id?.uuidString == peerId)
        }
    }

    @Test("An offline eligible peer takes over only when it registers again")
    func regressedControllerWaitsForAnOfflinePeer() async throws {
        try await withSiteTestApp { app, _, _, _ in
            let siteID = try await self.makeSite(app: app, name: "dc-handover-offline").requireID()
            _ = try await self.registerAgent(app: app, named: "handover-ctl", siteID: siteID)
            let peerId = try await self.registerAgent(app: app, named: "handover-peer", siteID: siteID)
            let peer = try #require(try await Agent.find(UUID(uuidString: peerId), on: app.db))
            peer.lastHeartbeat = Date().addingTimeInterval(-3600)
            try await peer.save(on: app.db)

            _ = try await self.registerAgent(
                app: app, named: "handover-ctl", siteID: siteID, networkCapability: .userMode)
            #expect(try await Site.find(siteID, on: app.db)?.$networkControllerAgent.id == nil)
            _ = try await self.registerAgent(app: app, named: "handover-peer", siteID: siteID)
            #expect(try await Site.find(siteID, on: app.db)?.$networkControllerAgent.id?.uuidString == peerId)
        }
    }

    @Test("An irreplaceable regressed controller keeps the designation")
    func regressedControllerKeepsDesignationWithNoPeer() async throws {
        try await withSiteTestApp { app, _, _, _ in
            // Clearing here would trade one silent failure for another: nothing
            // could claim the job, and the refusal would stop naming the node
            // the operator actually has to fix.
            let site = try await self.makeSite(app: app, name: "dc-nohandover")
            let siteID = try #require(site.id)
            let controllerId = try await self.registerAgent(
                app: app, named: "lonely-ctl", siteID: siteID)

            _ = try await self.registerAgent(
                app: app, named: "lonely-ctl", siteID: siteID, networkCapability: .userMode)
            #expect(
                try await Site.find(siteID, on: app.db)?.$networkControllerAgent.id?.uuidString
                    == controllerId)
        }
    }

    @Test("The sites API reports controller health")
    func siteResponseCarriesControllerHealth() async throws {
        try await withSiteTestApp { app, _, _, token in
            let site = try await self.makeSite(app: app, name: "dc-health")
            let siteID = try #require(site.id)
            let controllerId = try await self.registerAgent(
                app: app, named: "health-ctl", siteID: siteID)
            _ = try await self.registerAgent(app: app, named: "health-peer", siteID: siteID)

            func fetchSite() async throws -> SiteResponse {
                var found: SiteResponse?
                try await app.test(.GET, "/api/sites/\(siteID.uuidString)") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: token)
                } afterResponse: { res in
                    #expect(res.status == .ok)
                    found = try res.content.decode(SiteResponse.self)
                }
                return try #require(found)
            }

            let healthy = try await fetchSite()
            #expect(healthy.networkControllerStatus == .online)
            #expect(healthy.networkControllerIssue == nil)

            // Status flips as soon as the heartbeat lapses — before the grace
            // window makes it a refusal — so the outage is visible first.
            try await self.backdateHeartbeat(app: app, agentId: controllerId, bySeconds: 120)
            let quiet = try await fetchSite()
            #expect(quiet.networkControllerStatus == .offline)
            #expect(quiet.networkControllerIssue == nil)

            try await self.backdateHeartbeat(
                app: app, agentId: controllerId, bySeconds: self.wellPastGrace)
            let refusing = try await fetchSite()
            #expect(refusing.networkControllerStatus == .offline)
            #expect(refusing.networkControllerIssue?.contains("health-ctl") == true)
        }
    }

}

extension SiteTests {
    @Test("Class catalog edits preserve workload snapshots and generations")
    func resourceClassCatalogPersistence() async throws {
        try await withSiteTestApp { app, _, project, token in
            let site = try await self.makeSite(app: app, name: "Resource Classes")
            let initial = try site.resourceClasses()
            #expect(initial[0].policy == .guaranteed)
            #expect(initial[1].revision == 1)
            let vm = VM(
                name: "unchanged", description: "", image: "", projectID: try project.requireID(), environment: "test",
                cpu: 1, memory: 1024, disk: 0)
            vm.resourceClass = initial[0]
            try await vm.save(on: app.db)
            let generation = vm.generation
            let changed = try WorkloadResourceClassPolicy(
                kind: .burstable, cpuAllocationRatio: 8,
                memoryAllocationRatio: 2, cpuWeight: 200, memoryHighPercent: 70)
            try await app.testing().test(
                .PUT, "/api/sites/\(try site.requireID())",
                beforeRequest: { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: token)
                    try req.content.encode(UpdateSiteRequest(burstableResourcePolicy: changed))
                },
                afterResponse: { response async throws in
                    #expect(response.status == .ok)
                    let value = try response.content.decode(SiteResponse.self)
                    #expect(value.resourceClasses[1].policy == changed)
                    #expect(value.resourceClasses[1].revision == 2)
                    #expect(value.burstableAdmissionAvailable == false)
                })
            for field in [
                "cpuAllocationRatio", "memoryAllocationRatio", "cpuWeight", "memoryHighPercent",
                "maxTelemetryAgeSeconds",
            ] {
                var invalid = try #require(
                    try JSONSerialization.jsonObject(with: JSONEncoder().encode(changed)) as? [String: Any])
                invalid[field] = 0
                let data = try JSONSerialization.data(withJSONObject: ["burstableResourcePolicy": invalid])
                try await app.testing().test(
                    .PUT, "/api/sites/\(try site.requireID())",
                    beforeRequest: { req in
                        req.headers.bearerAuthorization = BearerAuthorization(token: token)
                        req.headers.contentType = .json
                        req.body = ByteBuffer(data: data)
                    }, afterResponse: { response in #expect(response.status == .badRequest) })
            }
            let reloaded = try #require(try await VM.find(vm.id, on: app.db))
            #expect(reloaded.resourceClass == initial[0])
            #expect(reloaded.generation == generation)
            try await app.testing().test(
                .PUT, "/api/sites/\(try site.requireID())",
                beforeRequest: { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: token)
                    try req.content.encode(UpdateSiteRequest(burstableResourcePolicy: .guaranteed))
                }, afterResponse: { response in #expect(response.status == .badRequest) })
        }
    }
}

extension SiteTests {
    @Test("A site offers burstable for what its online hosts can enforce")
    func burstableAvailabilityFollowsOnlineHosts() async throws {
        try await withSiteTestApp { app, _, project, token in
            let site = try await self.makeSite(app: app, name: "Burstable Site")
            let siteID = try site.requireID()
            func expect(_ backends: [WorkloadResourceClassBackend]) async throws {
                for path in ["/api/sites/\(siteID)", "/api/sites"] {
                    try await app.testing().test(
                        .GET, path,
                        beforeRequest: { $0.headers.bearerAuthorization = BearerAuthorization(token: token) },
                        afterResponse: { response async throws in
                            #expect(response.status == .ok)
                            let value =
                                path.hasSuffix("sites")
                                ? try response.content.decode(PagedResponse<SiteResponse>.self).items.first {
                                    $0.id == siteID
                                }
                                : try response.content.decode(SiteResponse.self)
                            #expect(value?.burstableBackends == backends)
                            #expect(value?.burstableAdmissionAvailable == !backends.isEmpty)
                        })
                }
            }
            try await expect([])
            let agent = try await TestDataBuilder(db: app.db).createAgent(named: "burstable-host", siteID: siteID)
            func evidence(_ backend: WorkloadResourceClassBackend, readback: Bool = true)
                -> WorkloadResourceClassEnforcement
            {
                .init(
                    backend: backend, controllersDelegated: true, stableOwnership: true,
                    preExecutionEnforcement: true, effectiveReadback: readback)
            }
            agent.resourceClassEnforcement = [
                evidence(.qemuVM), evidence(.jailedFirecrackerSandbox, readback: false),
            ]
            try await agent.save(on: app.db)
            try await expect([.qemuVM])
            agent.status = .offline
            try await agent.save(on: app.db)
            try await expect([])
        }
    }

    @Test("API class assignment rejects unenforceable and cross-organization references")
    func resourceClassAssignmentFailsClosed() async throws {
        try await withSiteTestApp { app, admin, project, token in
            let site = try await self.makeSite(app: app, name: "Class Selection")
            let image = try await TestDataBuilder(db: app.db).createImage(project: project, uploadedBy: admin)
            let builder = TestDataBuilder(db: app.db)
            let otherOrg = try await builder.createOrganization(name: "Other Class Org")
            let otherSite = Site(name: "Other Class Site", organizationScope: .organization(try otherOrg.requireID()))
            try await otherSite.save(on: app.db)
            for (siteID, classID, expected) in [
                (try site.requireID(), UUID(), HTTPStatus.notFound),
                (try otherSite.requireID(), WorkloadResourceClassSnapshot.guaranteedID, HTTPStatus.notFound),
            ] {
                let reference = ["siteID": siteID.uuidString, "classID": classID.uuidString]
                let projectID = try project.requireID().uuidString
                let vmBody: [String: Any] = [
                    "name": "blocked-vm", "imageId": try image.requireID().uuidString,
                    "projectId": projectID, "resourceClass": reference,
                ]
                try await app.testing().test(
                    .POST, "/api/vms",
                    beforeRequest: { request in
                        request.headers.bearerAuthorization = BearerAuthorization(token: token)
                        request.headers.contentType = .json
                        request.body = ByteBuffer(data: try JSONSerialization.data(withJSONObject: vmBody))
                    }, afterResponse: { response in #expect(response.status == expected) })
                let sandboxBody: [String: Any] = [
                    "name": "blocked-sandbox", "image": "example.test/worker:v1",
                    "projectId": projectID, "resourceClass": reference,
                ]
                try await app.testing().test(
                    .POST, "/api/sandboxes",
                    beforeRequest: { request in
                        request.headers.bearerAuthorization = BearerAuthorization(token: token)
                        request.headers.contentType = .json
                        request.body = ByteBuffer(data: try JSONSerialization.data(withJSONObject: sandboxBody))
                    }, afterResponse: { response in #expect(response.status == expected) })
            }
            let firecracker: [String: Any] = [
                "name": "blocked-vm", "imageId": try image.requireID().uuidString,
                "projectId": try project.requireID().uuidString, "hypervisorType": "firecracker",
                "networkName": "default",
                "resourceClass": [
                    "siteID": try site.requireID().uuidString,
                    "classID": WorkloadResourceClassSnapshot.burstableID.uuidString,
                ],
            ]
            try await app.testing().test(
                .POST, "/api/vms",
                beforeRequest: { request in
                    request.headers.bearerAuthorization = BearerAuthorization(token: token)
                    request.headers.contentType = .json
                    request.body = ByteBuffer(data: try JSONSerialization.data(withJSONObject: firecracker))
                },
                afterResponse: { response in
                    #expect(response.status == .unprocessableEntity)
                    #expect(response.body.string.contains("needs a QEMU VM or a sandbox"))
                })
            #expect(try await VM.query(on: app.db).count() == 0)
            #expect(try await Sandbox.query(on: app.db).count() == 0)
        }
    }

    @Test("A read-only member cannot configure resource class policy")
    func resourceClassCatalogRequiresSiteManage() async throws {
        try await withSiteTestApp { app, _, project, _ in
            let site = try await self.makeSite(app: app, name: "Protected Class Catalog")
            let builder = TestDataBuilder(db: app.db)
            let member = try await builder.createUser(username: "class-reader", email: "reader@example.test")
            let org = try #require(try await project.$organization.get(on: app.db))
            try await builder.addUserToOrganization(user: member, organization: org, role: "member")
            let token = try await member.generateAPIKey(on: app.db)
            try await app.testing().test(
                .PUT, "/api/sites/\(try site.requireID())",
                beforeRequest: { request in
                    request.headers.bearerAuthorization = BearerAuthorization(token: token)
                    try request.content.encode(UpdateSiteRequest(burstableResourcePolicy: .burstable))
                }, afterResponse: { response in #expect(response.status == .forbidden) })
            let unchanged = try #require(try await Site.find(site.id, on: app.db))
            #expect(unchanged.burstableResourceClass == nil)
        }
    }
}

extension SiteTests {
    @Test("A conditional class edit preserves site metadata and rejects a stale revision")
    func conditionalBurstablePolicy() async throws {
        try await withSiteTestApp { app, _, _, token in
            let site = try await self.makeSite(app: app, name: "Conditional Class")
            let id = try site.requireID()
            let path = "/api/sites/\(id)/burstable-policy"
            site.labels = ["operator": "other"]
            try await site.save(on: app.db)
            let changed = try WorkloadResourceClassPolicy(
                kind: .burstable, cpuAllocationRatio: 8,
                memoryAllocationRatio: 2, cpuWeight: 200, memoryHighPercent: 70)
            try await app.testing().test(
                .PUT, path,
                beforeRequest: { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: token)
                    try req.content.encode(SiteController.UpdateBurstablePolicy(expectedRevision: 1, policy: changed))
                },
                afterResponse: { response async throws in
                    #expect(response.status == .ok)
                    let value = try response.content.decode(SiteResponse.self)
                    #expect(value.labels == ["operator": "other"])
                    #expect(value.resourceClasses[1].revision == 2)
                })
            try await app.testing().test(
                .PUT, path,
                beforeRequest: { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: token)
                    try req.content.encode(
                        SiteController.UpdateBurstablePolicy(expectedRevision: 1, policy: .burstable))
                }, afterResponse: { response in #expect(response.status == .conflict) })
            let saved = try #require(try await Site.find(id, on: app.db))
            #expect(try saved.resourceClasses()[1].policy == changed)
            #expect(saved.labels == ["operator": "other"])
        }
    }
}
