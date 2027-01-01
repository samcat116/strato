import AppTestSupport
import Fluent
import Foundation
import StratoShared
import Testing
import Vapor

@testable import App

/// A change wakes every host whose desired state it alters, and not the whole
/// fleet (#2268).
@Suite("Desired state scope", .serialized, .postgresFixture)
struct DesiredStateScopeTests {
    /// Three sites with a network controller each. The network `front` in site
    /// `a` has a VM on `a-vm`, `back` in site `b` has one on `b-vm`, and one DNS
    /// zone is attached to both. Nothing runs on `a-idle` or in site `c`.
    private struct Fixture {
        let app: Application
        let token: String
        let project: Project
        let organizationID: UUID
        let siteA: Site
        let siteB: Site
        let siteC: Site
        let front: LogicalNetwork
        let back: LogicalNetwork
        let frontVM: VM
        let group: UUID
        let zone: UUID

        static let everyHostOfTheZone: Set = ["a-controller", "a-vm", "b-controller", "b-vm"]
        static let siteAHosts: Set = ["a-controller", "a-vm", "a-idle"]

        @discardableResult
        func send(_ method: HTTPMethod, _ path: String, _ body: [String: Any]? = nil) async throws -> [String: Any] {
            let response = try await app.send(method, path, json: body, token: token)
            try #require((200..<300).contains(response.status.code), "\(method) \(path): \(response.body.string)")
            guard response.body.readableBytes > 0 else { return [:] }
            return try JSONSerialization.jsonObject(with: Data(buffer: response.body)) as? [String: Any] ?? [:]
        }

        func id(_ object: [String: Any]) throws -> String { try #require(object["id"] as? String) }

        /// The change must alter some host's desired state, or it proves nothing.
        func expect(
            _ hosts: Set<String>, wokenBy what: Comment, sourceLocation: SourceLocation = #_sourceLocation,
            _ change: () async throws -> Void
        ) async throws {
            let result = try await WokenHosts.during(on: app, change)
            #expect(!result.affected.isEmpty, "\(what) changed nothing", sourceLocation: sourceLocation)
            #expect(result.missed.isEmpty, what, sourceLocation: sourceLocation)
            #expect(result.woken == hosts, what, sourceLocation: sourceLocation)
        }
    }

    private func withFixture(_ test: (Fixture) async throws -> Void) async throws {
        try await withTestApp { app in
            let builder = TestDataBuilder(db: app.db)
            let owner = try await builder.createAuthenticatedProject(prefix: "scope", systemAdmin: true)
            let scope = OrganizationScope.organization(try owner.organization.requireID())
            var sites: [String: Site] = [:]
            var hostIDs: [String: String] = [:]
            for (name, hosts) in [
                ("a", ["controller", "vm", "idle"]), ("b", ["controller", "vm"]), ("c", ["controller"]),
            ] {
                let site = try await builder.createSite(name: name, organizationScope: scope)
                for host in hosts {
                    hostIDs["\(name)-\(host)"] = try await builder.registerAgent(
                        on: app, named: "\(name)-\(host)", resolverCapable: true, siteID: site.requireID(),
                        organizationScope: scope)
                }
                site.$networkControllerAgent.id = UUID(uuidString: try #require(hostIDs["\(name)-controller"]))
                try await site.save(on: app.db)
                sites[name] = site
            }

            let group = SecurityGroup(projectID: try owner.project.requireID(), name: "web")
            try await group.save(on: app.db)
            let zone = DNSZone(name: "scope.internal", projectID: try owner.project.requireID())
            try await zone.save(on: app.db)
            var networks: [LogicalNetwork] = []
            var vms: [VM] = []
            for (index, (name, site)) in [("front", "a"), ("back", "b")].enumerated() {
                let network = try await builder.createNetwork(
                    name: name, project: owner.project, subnet: "10.\(index).0.0/24", gateway: "10.\(index).0.1",
                    site: sites[site])
                network.resolverIndex = index + 1
                network.$primaryDNSZone.id = try zone.requireID()
                try await network.save(on: app.db)
                try await DNSZoneNetwork(zoneID: zone.requireID(), logicalNetworkID: network.requireID())
                    .save(on: app.db)
                let vm = try await builder.createVM(name: "\(name)-vm", project: owner.project)
                vm.hostname = name
                vm.hypervisorId = hostIDs["\(site)-vm"]
                vm.setFixtureDesiredStatus(.running)
                vm.status = .running
                try await vm.save(on: app.db)
                try await attachBootVolume(to: vm, on: vm.hypervisorId, using: app.db)
                let interface = VMNetworkInterface(
                    vmID: try vm.requireID(), logicalNetworkID: try network.requireID(),
                    macAddress: MACAllocator.generateCandidate().description)
                try await interface.save(on: app.db)
                try await VMInterfaceAddress(
                    interfaceID: interface.requireID(), logicalNetworkID: network.requireID(), family: .ipv4,
                    address: "10.\(index).0.10", prefixLength: 24
                ).save(on: app.db)
                try await VMInterfaceSecurityGroup(
                    interfaceID: interface.requireID(), securityGroupID: group.requireID()
                ).save(on: app.db)
                networks.append(network)
                vms.append(vm)
            }
            try await test(
                Fixture(
                    app: app, token: owner.token, project: owner.project,
                    organizationID: owner.organization.requireID(), siteA: #require(sites["a"]),
                    siteB: #require(sites["b"]), siteC: #require(sites["c"]), front: networks[0], back: networks[1],
                    frontVM: vms[0], group: group.requireID(), zone: zone.requireID()))
        }
    }

    @Test("Firewall rules wake the network controllers of the sites the project runs in")
    func securityGroups() async throws {
        try await withFixture { fixture in
            let path = "/api/security-groups/\(fixture.group)"
            let rule: [String: Any] = ["direction": "ingress", "ethertype": "ipv4", "protocolName": "tcp"]
            var ruleID = ""
            try await fixture.expect(["a-controller", "b-controller"], wokenBy: "new rule") {
                ruleID = try fixture.id(try await fixture.send(.POST, "\(path)/rules", rule))
            }
            try await fixture.expect(["a-controller", "b-controller"], wokenBy: "deleted rule") {
                try await fixture.send(.DELETE, "\(path)/rules/\(ruleID)")
            }

            let other = try fixture.id(
                try await fixture.send(
                    .POST, "/api/security-groups",
                    ["name": "db", "projectId": fixture.project.requireID().uuidString]))
            let target = ["vmId": try fixture.frontVM.requireID().uuidString]
            // The VM's own host also learns which groups its interface is in.
            for action in ["attach", "detach"] {
                try await fixture.expect(["a-controller", "a-vm", "b-controller"], wokenBy: "\(action)ed group") {
                    try await fixture.send(.POST, "/api/security-groups/\(other)/\(action)", target)
                }
            }
        }
    }

    @Test("A group attached to a VM that is being moved also wakes the host it is moving to")
    func securityGroupsOfAMovingVM() async throws {
        try await withFixture { fixture in
            let vm = fixture.frontVM
            let destination = try #require(
                try await Agent.query(on: fixture.app.db).filter(\.$name == "a-idle").first()?.requireID())
            try await VMMigration(
                vmID: vm.requireID(), sourceAgentID: #require(vm.hypervisorId.flatMap(UUID.init(uuidString:))),
                targetAgentID: destination, requestedByID: nil, deadline: Date().addingTimeInterval(600)
            ).create(on: fixture.app.db)

            let other = try fixture.id(
                try await fixture.send(
                    .POST, "/api/security-groups",
                    ["name": "db", "projectId": fixture.project.requireID().uuidString]))
            for action in ["attach", "detach"] {
                try await fixture.expect(
                    Fixture.siteAHosts.union(["b-controller"]), wokenBy: "\(action)ed group of a moving VM"
                ) {
                    try await fixture.send(
                        .POST, "/api/security-groups/\(other)/\(action)", ["vmId": vm.requireID().uuidString])
                }
            }
        }
    }

    @Test("ACLs, load balancers and floating IPs wake the network controller of the network's site")
    func siteTopology() async throws {
        try await withFixture { fixture in
            let network = try fixture.front.requireID().uuidString
            let project = try fixture.project.requireID().uuidString
            try await fixture.expect(["a-controller"], wokenBy: "new ACL") {
                try await fixture.send(.POST, "/api/networks/\(network)/acl")
            }
            try await fixture.expect(["a-controller"], wokenBy: "new ACL rule") {
                try await fixture.send(
                    .POST, "/api/networks/\(network)/acl/rules",
                    [
                        "ruleNumber": 100, "direction": "ingress", "ethertype": "ipv4", "action": "allow",
                        "remoteCIDR": "0.0.0.0/0",
                    ])
            }
            try await fixture.expect(["a-controller"], wokenBy: "deleted ACL") {
                try await fixture.send(.DELETE, "/api/networks/\(network)/acl")
            }

            var loadBalancer = ""
            try await fixture.expect(["a-controller"], wokenBy: "new load balancer") {
                loadBalancer = try fixture.id(
                    try await fixture.send(
                        .POST, "/api/load-balancers",
                        ["name": "lb", "projectId": project, "logicalNetworkId": network, "protocol": "tcp"]))
            }
            try await fixture.expect(["a-controller"], wokenBy: "new listener") {
                try await fixture.send(
                    .POST, "/api/load-balancers/\(loadBalancer)/listeners", ["port": 80, "backendPort": 8080])
            }
            try await fixture.expect(["a-controller"], wokenBy: "deleted load balancer") {
                try await fixture.send(.DELETE, "/api/load-balancers/\(loadBalancer)")
            }

            let pool = try fixture.id(
                try await fixture.send(
                    .POST, "/api/floating-ip-pools",
                    [
                        "name": "public", "cidr": "203.0.113.0/24", "siteId": fixture.siteA.requireID().uuidString,
                        "organizationId": fixture.organizationID.uuidString,
                    ]))
            let address = try fixture.id(
                try await fixture.send(.POST, "/api/floating-ips", ["poolId": pool, "projectId": project]))
            try await fixture.expect(["a-controller"], wokenBy: "attached floating IP") {
                try await fixture.send(
                    .POST, "/api/floating-ips/\(address)/attach", ["vmId": fixture.frontVM.requireID().uuidString])
            }
            try await fixture.expect(["a-controller"], wokenBy: "detached floating IP") {
                try await fixture.send(.POST, "/api/floating-ips/\(address)/detach")
            }
        }
    }

    @Test("A floating IP pool that was moved meanwhile wakes the site it was in last", arguments: [false, true])
    func poolMovedMeanwhile(deleted: Bool) async throws {
        try await withFixture { fixture in
            let pool = FloatingIPPool(
                name: "public", cidr: "203.0.113.0/24", siteID: try fixture.siteA.requireID(),
                organizationScope: .organization(fixture.organizationID))
            try await pool.save(on: fixture.app.db)
            let id = try pool.requireID()
            let path = "/api/floating-ip-pools/\(id)"
            let siteC = try fixture.siteC.requireID().uuidString

            let result = try await WokenHosts.during(on: fixture.app) {
                let request = try await fixture.app.db.transaction { db in
                    try await IPAMService.lockFloatingIPPoolAllocation(id, on: db)
                    let request = Task { () async throws -> Void in
                        if deleted {
                            try await fixture.send(.DELETE, path)
                        } else {
                            try await fixture.send(.PUT, path, ["siteId": siteC])
                        }
                    }
                    // It read the pool in site `a`, and now waits for the lock.
                    try await waitForLockWaiters(1, on: fixture.app.db)
                    try await FloatingIPPool.query(on: db).filter(\.$id == id)
                        .set(\.$site.$id, to: fixture.siteB.requireID()).update()
                    return request
                }
                try await request.value
            }
            #expect(result.woken == (deleted ? ["b-controller", "b-vm"] : ["b-controller", "b-vm", "c-controller"]))
        }
    }

    @Test("Names wake every host that answers for their zone, in all its sites")
    func names() async throws {
        try await withFixture { fixture in
            let records = "/api/dns-zones/\(fixture.zone)/records"
            var record = ""
            try await fixture.expect(Fixture.everyHostOfTheZone, wokenBy: "new record") {
                record = try fixture.id(
                    try await fixture.send(.POST, records, ["name": "www", "type": "A", "value": "10.0.0.9"]))
            }
            try await fixture.expect(Fixture.everyHostOfTheZone, wokenBy: "deleted record") {
                try await fixture.send(.DELETE, "\(records)/\(record)")
            }
            try await fixture.expect(Fixture.everyHostOfTheZone, wokenBy: "renamed VM") {
                try await fixture.send(
                    .PUT, "/api/vms/\(fixture.frontVM.requireID())", ["hostname": "renamed"])
            }

            let network = "/api/networks/\(try fixture.back.requireID())"
            try await fixture.expect(Fixture.everyHostOfTheZone, wokenBy: "cleared primary zone") {
                try await fixture.send(.PUT, network, ["clearPrimaryDnsZone": true])
            }
            try await fixture.expect(Fixture.everyHostOfTheZone, wokenBy: "detached zone") {
                try await fixture.send(
                    .DELETE, "/api/dns-zones/\(fixture.zone)/networks/\(fixture.back.requireID())")
            }
            try await fixture.expect(["a-controller", "a-vm"], wokenBy: "record of a zone in one site") {
                try await fixture.send(.POST, records, ["name": "www", "type": "A", "value": "10.0.0.9"])
            }
        }
    }

    @Test("A network's settings wake its hosts, and its routing the whole site")
    func networks() async throws {
        try await withFixture { fixture in
            let path = "/api/networks/\(try fixture.front.requireID())"
            try await fixture.expect(["a-controller", "a-vm"], wokenBy: "DNS servers") {
                try await fixture.send(.PUT, path, ["dnsServers": ["9.9.9.9"]])
            }
            try await fixture.expect(
                Fixture.siteAHosts.union(Fixture.everyHostOfTheZone), wokenBy: "external access"
            ) {
                try await fixture.send(.PUT, path, ["externalAccess": false])
            }
        }
    }

    @Test("A site's settings wake its hosts and no others")
    func sites() async throws {
        try await withFixture { fixture in
            let host = try #require(
                try await Agent.query(on: fixture.app.db).filter(\.$name == "a-idle").first()?.requireID())
            try await fixture.expect(Fixture.siteAHosts, wokenBy: "moved network controller") {
                try await fixture.send(
                    .PUT, "/api/sites/\(fixture.siteA.requireID())", ["networkControllerAgentId": host.uuidString])
            }
        }
    }

    @Test("Stopping a VM wakes its host alone, deleting it the network controller as well")
    func lifecycle() async throws {
        try await withFixture { fixture in
            let path = "/api/vms/\(try fixture.frontVM.requireID())"
            try await fixture.expect(["a-vm"], wokenBy: "stop") {
                try await fixture.send(.POST, "\(path)/stop")
            }
            try await fixture.expect(["a-controller", "a-vm"], wokenBy: "deletion") {
                try await fixture.send(.DELETE, path)
            }
        }
    }

    @Test("What no host is sent wakes none, but is still announced")
    func nothingToSend() async throws {
        try await withFixture { fixture in
            let rings = await fixture.app.desiredStatePollRegistry.ringCount
            let result = try await WokenHosts.during(on: fixture.app) {
                await fixture.app.agentService.syncDesiredState(of: .noHost)
            }
            #expect(result.woken.isEmpty)
            // The two rings of the comparison itself, and the one for the outside
            // DNS exporter.
            #expect(await fixture.app.desiredStatePollRegistry.ringCount == rings + 3)
        }
    }
}
