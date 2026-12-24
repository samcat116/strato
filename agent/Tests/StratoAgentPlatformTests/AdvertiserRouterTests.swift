import StratoShared
import Testing

@testable import StratoAgentCore

@Suite("Advertiser routers")
struct AdvertiserRouterTests {
    private func site(_ type: SiteUplinkType) -> DesiredSiteUplink {
        DesiredSiteUplink(type: type, gatewayCIDR: "203.0.113.1/24", addressPools: [], gatewayHosts: [])
    }

    @Test("Only routed sites have them, one for each host", arguments: [SiteUplinkType.bgp, .peered])
    func routedSites(type: SiteUplinkType) {
        let routers = AdvertiserRouter.desired(site: site(type), chassis: ["h2", "h1", "h2"])
        #expect(routers.map(\.chassis) == ["h1", "h2"])
        #expect(AdvertiserRouter.desired(site: site(.lan), chassis: ["h1"]).isEmpty)
        #expect(AdvertiserRouter.desired(site: nil, chassis: ["h1"]).isEmpty)
    }

    @Test("Each router is tied to its host and writes only what lives there")
    func options() {
        let router = AdvertiserRouter(chassis: "h1")
        #expect(router.options["chassis"] == "h1")
        #expect(router.options["dynamic-routing-redistribute"] == "lb,nat")
        #expect(router.options["dynamic-routing-redistribute-local-only"] == "true")
        #expect(router.options["dynamic-routing-vrf-id"] == "4200")
    }

    @Test("MAC addresses are stable, well formed and differ between hosts")
    func macs() {
        let macs = ["h1", "h2", "a-host-with-a-long-name"].map { AdvertiserRouter(chassis: $0).mac }
        #expect(Set(macs).count == 3)
        for mac in macs {
            #expect(mac.wholeMatch(of: /02:04(:[0-9a-f]{2}){4}/) != nil, "\(mac)")
        }
        #expect(AdvertiserRouter(chassis: "h1").mac == macs[0])
    }

    @Test("OVN versions are read from northd's own version text")
    func versions() {
        #expect(OVNVersion("26.03.0-21.9.0-88.0-81.10") == OVNVersion(major: 26, minor: 3))
        #expect(OVNVersion("26.03.0-21.9.0-88.0-81.10")!.description == "26.03")
        #expect(OVNVersion("25.09.2")! < AdvertiserRouter.minimumOVN)
        #expect(OVNVersion("27.03")! > AdvertiserRouter.minimumOVN)
        #expect(OVNVersion("") == nil)
    }
}
