import Fluent
import AppTestSupport
import StratoShared
import Testing
import Vapor

@testable import App

@Suite("Normalize stored network ranges migration", .serialized, .postgresFixture)
struct NormalizeStoredNetworkRangesTests {
    @Test("Rows stored as typed are rewritten once and reach the agents again; others keep their generation")
    func rewritesLooseRows() async throws {
        try await withProjectApp(prefix: "ranges") { app, builder, fixture in
            let project = fixture.project
            let siteID = try await builder.placementSite(for: project).requireID()
            func network(_ name: String, _ subnet: String, _ gateway: String, dns: [String]) async throws -> UUID {
                let network = LogicalNetwork(
                    name: name, subnet: subnet, gateway: gateway, projectID: try project.requireID(),
                    dnsServers: dns, siteID: siteID)
                try await network.save(on: app.db)
                return try network.requireID()
            }
            func group(_ name: String, _ ranges: [(SecurityGroupRule.Ethertype, String?)]) async throws -> UUID {
                let group = SecurityGroup(projectID: try project.requireID(), name: name)
                try await group.save(on: app.db)
                for (ethertype, range) in ranges {
                    try await SecurityGroupRule(
                        securityGroupID: group.requireID(), direction: .ingress, ethertype: ethertype,
                        remoteCIDR: range
                    ).save(on: app.db)
                }
                return try group.requireID()
            }
            let loose = try await network("loose", "010.63.0.5//+24", "+10.63.0.01", dns: ["01.1.1.1", "FD00::53"])
            let clean = try await network("clean", "10.64.0.0/24", "10.64.0.1", dns: ["1.1.1.1", "fd00::53"])
            let looseGroup = try await group(
                "loose", [(.ipv4, "10.0.0.5/24"), (.ipv4, "010.1.0.0/016"), (.ipv6, "FD00:0::5/064")])
            let cleanGroup = try await group("clean", [(.ipv4, "10.0.0.0/8"), (.ipv6, nil)])
            let before = try await (
                #require(LogicalNetwork.find(loose, on: app.db)).generation,
                #require(LogicalNetwork.find(clean, on: app.db)).generation,
                #require(SecurityGroup.find(looseGroup, on: app.db)).generation,
                #require(SecurityGroup.find(cleanGroup, on: app.db)).generation
            )

            // The second run finds nothing left to do.
            try await NormalizeStoredNetworkRanges().prepare(on: app.db)
            try await NormalizeStoredNetworkRanges().prepare(on: app.db)

            let rewritten = try #require(try await LogicalNetwork.find(loose, on: app.db))
            #expect(rewritten.subnet == "10.63.0.0/24")
            #expect(rewritten.gateway == "10.63.0.1")
            #expect(rewritten.dnsServers == ["1.1.1.1", "fd00::53"])
            #expect(rewritten.generation == before.0 + 1)
            let untouched = try #require(try await LogicalNetwork.find(clean, on: app.db))
            #expect(untouched.generation == before.1)
            let ranges = try await SecurityGroupRule.query(on: app.db)
                .filter(\.$securityGroup.$id == looseGroup).all().compactMap(\.remoteCIDR)
            #expect(Set(ranges) == ["10.0.0.0/24", "10.1.0.0/16", "fd00::/64"])
            #expect(try await SecurityGroup.find(looseGroup, on: app.db)?.generation == before.2 + 1)
            #expect(try await SecurityGroup.find(cleanGroup, on: app.db)?.generation == before.3)
        }
    }

    @Test("Text that never was a range or an address stays as it is")
    func leavesOtherText() {
        for text in ["", "any", "10.0.0.0", "10.0.0.0/33", "10.0.0/24"] {
            #expect(NormalizeStoredNetworkRanges.range(text) == text)
        }
        #expect(NormalizeStoredNetworkRanges.address("resolver.example") == "resolver.example")
    }
}
