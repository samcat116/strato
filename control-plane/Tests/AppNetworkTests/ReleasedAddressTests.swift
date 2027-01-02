import AppTestSupport
import Fluent
import SQLKit
import StratoShared
import Testing
import Vapor

@testable import App

/// A new owner of an address loses its neighbors' replies until they forget the
/// old one's MAC address, so an address that was just given back comes last
/// (#2222).
@Suite("Released addresses", .serialized, .postgresFixture)
struct ReleasedAddressTests {
    /// A network with room for five addresses after its gateway, by default.
    private func withNetwork(
        subnet: String = "10.9.0.0/29",
        _ body: (Application, LogicalNetwork, VM, Project) async throws -> Void
    ) async throws {
        try await withTestApp { app in
            let builder = TestDataBuilder(db: app.db)
            let organization = try await builder.createOrganization(name: "Addresses")
            let project = try await builder.createProject(
                name: "Addresses", description: "", organization: organization)
            let network = try await builder.createNetwork(
                name: "small", project: project, subnet: subnet, gateway: "10.9.0.1")
            network.subnet6 = "fd42:9::/64"
            network.gateway6 = "fd42:9::1"
            try await network.save(on: app.db)
            let vm = try await builder.createVM(name: "owner", project: project)
            try await body(app, network, vm, project)
        }
    }

    /// Takes an address the way a create does, in one transaction.
    @discardableResult
    private func takeNIC(
        _ index: Int, for vm: VM, on network: LogicalNetwork, app: Application
    ) async throws -> (nic: VMNetworkInterface, ipv4: String, ipv6: String) {
        try await app.db.transaction { db in
            let networkID = try network.requireID()
            let nic = VMNetworkInterface(
                vmID: try vm.requireID(), logicalNetworkID: networkID,
                macAddress: MACAllocator.generateCandidate().description, deviceName: "net\(index)", orderIndex: index)
            try await nic.save(on: db)
            let ipv4 = try #require(try await IPAMService.allocateIP(for: network, on: db))
            let ipv6 = try #require(try await IPAMService.allocateIPv6(for: network, on: db))
            for (family, address, prefix) in [
                (IPFamily.ipv4, ipv4.ipAddress, ipv4.prefixLength), (.ipv6, ipv6.ipAddress, ipv6.prefixLength),
            ] {
                try await VMInterfaceAddress(
                    interfaceID: try nic.requireID(), logicalNetworkID: networkID, family: family,
                    address: address, prefixLength: prefix
                ).save(on: db)
            }
            return (nic, ipv4.ipAddress, ipv6.ipAddress)
        }
    }

    private func releasedCount(_ app: Application) async throws -> Int {
        try await app.db.requireSQL().raw("SELECT count(*) AS n FROM released_addresses").first()?
            .decode(column: "n", as: Int.self) ?? 0
    }

    @Test("A new interface doesn't get the address that was just given back")
    func freshAddressFirst() async throws {
        try await withNetwork { app, network, vm, _ in
            let first = try await takeNIC(0, for: vm, on: network, app: app)
            #expect(first.ipv4 == "10.9.0.2")
            #expect(first.ipv6 == "fd42:9::100")
            // Deleting the interface takes its addresses along, as deleting a VM does.
            try await first.nic.delete(on: app.db)
            let second = try await takeNIC(1, for: vm, on: network, app: app)
            #expect(second.ipv4 == "10.9.0.3")
            #expect(second.ipv6 == "fd42:9::101")
            try await second.nic.delete(on: app.db)
            let third = try await takeNIC(2, for: vm, on: network, app: app)
            #expect(third.ipv4 == "10.9.0.4")
            #expect(third.ipv6 == "fd42:9::102")
            // Of IPv6, only the highest release is kept.
            #expect(try await releasedCount(app) == 3)
        }
    }

    @Test("The highest release is the highest address, not the last one in the alphabet")
    func addressesCompareAsNumbers() async throws {
        try await withNetwork(subnet: "10.9.0.0/24") { app, network, vm, _ in
            let networkID = try network.requireID()
            for address in ["10.9.0.9", "10.9.0.11", "10.9.0.10", "fd42:9::fff", "fd42:9::1000", "fd42:9::200"] {
                try await app.db.requireSQL().raw(
                    """
                    INSERT INTO released_addresses (logical_network_id, address, released_at)
                    VALUES (\(bind: networkID), \(bind: address)::inet, now())
                    """
                ).run()
            }
            let taken = try await takeNIC(0, for: vm, on: network, app: app)
            #expect(taken.ipv4 == "10.9.0.12")
            #expect(taken.ipv6 == "fd42:9::1001")
            // All three of IPv4, and the highest of IPv6.
            #expect(try await releasedCount(app) == 4)
        }
    }

    @Test("Once every address was used, the one that has been free the longest is next, until none is left")
    func longestFreeNext() async throws {
        try await withNetwork { app, network, vm, project in
            var nics: [VMNetworkInterface] = []
            for index in 0..<5 { nics.append(try await takeNIC(index, for: vm, on: network, app: app).nic) }
            await #expect(throws: IPAMService.IPAMError.poolExhausted(network: "small", subnet: "10.9.0.0/29")) {
                try await takeNIC(9, for: vm, on: network, app: app)
            }
            // .5, then .3, then .6, which is the address released last.
            for index in [3, 1, 4] { try await nics[index].delete(on: app.db) }
            #expect(try await takeNIC(3, for: vm, on: network, app: app).ipv4 == "10.9.0.5")

            // Load balancers draw from the same addresses and give them back.
            let loadBalancer = LoadBalancer(
                name: "lb", projectID: try project.requireID(), logicalNetworkID: try network.requireID(),
                vip: "10.9.0.3", protocolName: .tcp)
            try await app.db.transaction { db in
                #expect(try await IPAMService.allocateIP(for: network, on: db)?.ipAddress == "10.9.0.3")
                try await loadBalancer.save(on: db)
            }
            try await loadBalancer.delete(on: app.db)
            #expect(try await takeNIC(1, for: vm, on: network, app: app).ipv4 == "10.9.0.6")
            #expect(try await takeNIC(4, for: vm, on: network, app: app).ipv4 == "10.9.0.3")
        }
    }

    @Test("Gaps from before the releases were recorded come before every recorded release")
    func unrecordedGapsFirst() async throws {
        try await withNetwork { app, network, vm, _ in
            var nics: [VMNetworkInterface] = []
            for index in 0..<5 { nics.append(try await takeNIC(index, for: vm, on: network, app: app).nic) }
            try await nics[2].delete(on: app.db)
            try await app.db.requireSQL().raw("DELETE FROM released_addresses").run()
            try await nics[0].delete(on: app.db)
            #expect(try await takeNIC(0, for: vm, on: network, app: app).ipv4 == "10.9.0.4")
        }
    }

    @Test("A sandbox's address counts, and a deleted network leaves nothing behind")
    func sandboxesAndNetworkDeletion() async throws {
        try await withNetwork { app, network, vm, project in
            let sandbox = try await TestDataBuilder(db: app.db).createSandbox(name: "box", project: project)
            let networkID = try network.requireID()
            let nic = SandboxNetworkInterface(
                sandboxID: try sandbox.requireID(), logicalNetworkID: networkID,
                macAddress: MACAllocator.generateCandidate().description)
            try await nic.save(on: app.db)
            try await SandboxInterfaceAddress(
                interfaceID: try nic.requireID(), logicalNetworkID: networkID, family: .ipv4,
                address: "10.9.0.2", prefixLength: 29
            ).save(on: app.db)
            try await nic.delete(on: app.db)
            let taken = try await takeNIC(0, for: vm, on: network, app: app)
            #expect(taken.ipv4 == "10.9.0.3")
            try await taken.nic.delete(on: app.db)
            #expect(try await releasedCount(app) == 3)
            try await network.delete(on: app.db)
            #expect(try await releasedCount(app) == 0)
        }
    }
}
