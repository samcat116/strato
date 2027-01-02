#if os(Linux)
import Foundation
import StratoAgentCore
import StratoShared
import Testing

@testable import StratoAgentRuntime

@Suite("NAT64 upstream watch")
struct NAT64ReadinessTests {
    private let route = #"[{"dst":"default","dev":"eth0"}]"#

    @Test("A delayed prepare cannot roll back placement while both translators are authorized")
    func delayedPrepare() async throws {
        let service = NetworkServiceLinux(logger: .init(label: "test"))
        let id = UUID()
        let a = UUID()
        let b = UUID()
        var placed = DesiredSiteUplink(
            type: .lan, gatewayCIDR: "192.0.2.1/24", addressPools: [],
            gatewayHosts: [SiteUplinkGatewayHost(agentId: b, name: "b")],
            hosts: [
                SiteUplinkHost(agentId: a, name: "a", chassisName: "ovn-a"),
                SiteUplinkHost(agentId: b, name: "b", chassisName: "ovn-b"),
            ])
        placed.translation.managed = true
        placed.translation.runTranslator = true
        await service.recordPlacement(placed, network: id)
        var prepare = placed
        prepare.gatewayHosts.values = [SiteUplinkGatewayHost(agentId: a, name: "a")]
        var network = DesiredNetworkState(
            networkId: id, name: "test", subnet: "10.1.0.0/24", gateway: "10.1.0.1",
            routerKey: "test", externalAccess: true, generation: 1)
        let stale = await service.acceptedUplink(prepare, networks: [network], authoritative: true)
        #expect(stale?.gatewayChassisNames == ["ovn-b"])
        network.generation = 3
        let newer = await service.acceptedUplink(prepare, networks: [network], authoritative: true)
        #expect(newer?.gatewayChassisNames == ["ovn-a"])
    }

    @Test("A lost route fails the next check even with a working tunnel", arguments: [true, false])
    func lossAndRecovery(lan: Bool) async {
        let network = NetworkServiceLinux(logger: .init(label: "test"))
        await network.prepareTranslator(lan: lan)
        #expect(await network.sample(route) == true)
        #expect(await network.sample("bad JSON") == true)
        #expect(await network.sample("[]") == false)
        #expect(await network.translatorLinks == ["eth0"])
        #expect(await network.sample("bad JSON") == false)
        #expect(await network.sample(#"[{"dst":"1.1.1.1","dev":"eth0"}]"#) == false)
        #expect(await network.sample(route, recovery: .ready) == true)
        #expect(await network.isTranslatorWaitingForRoute == false)
    }

    @Test("Neither a new link nor a restored route overrides failed reconciliation")
    func failedRecovery() async {
        let network = NetworkServiceLinux(logger: .init(label: "test"))
        await network.prepareTranslator(lan: true)
        let failed = HostUplinkStatus.failed("Tayga did not restart")
        #expect(await network.sample(#"[{"dst":"default","dev":"eth1"}]"#, recovery: failed) == false)
        #expect(await network.translatorHealth() == failed)
        #expect(await network.sample(route) == false)
    }

    @Test("Route loss during recovery prevents a stale success")
    func staleRecovery() async {
        let network = NetworkServiceLinux(logger: .init(label: "test"))
        await network.prepareTranslator(lan: true)
        #expect(await network.sample("[]") == false)
        for defaults: String? in [nil, "bad JSON", "[]", #"[{"dst":"default","dev":"eth1"}]"#] {
            await network.confirmTranslator(defaults: defaults, ingress: NAT64.bridge)
            #expect(await network.isTranslatorWaitingForRoute)
            #expect(await network.translatorHealth() != .ready)
        }
    }

    @Test("Revocation while reading the route cannot trigger recovery")
    func revoked() async {
        let network = NetworkServiceLinux(logger: .init(label: "test"))
        await network.prepareTranslator(lan: true)
        #expect(await network.sample("[]") == false)
        let ready = await network.translatorReady(
            readDefaults: { network in
                network.siteUplink = nil
                return #"[{"dst":"default","dev":"eth0"}]"#
            },
            checkLocal: { _ in Issue.record("Unexpected probe") },
            apply: { _ in Issue.record("Unexpected reconfiguration") })
        #expect(ready == nil)
    }

    @Test("A failed read after revocation must not probe or restart Tayga")
    func revokedDuringFailedRead() async {
        let network = NetworkServiceLinux(logger: .init(label: "test"))
        await network.prepareTranslator(lan: true)
        let ready = await network.translatorReady(
            readDefaults: { network in
                network.siteUplink = nil
                throw CancellationError()
            },
            checkLocal: { _ in Issue.record("Unexpected local repair") },
            apply: { _ in Issue.record("Unexpected reconfiguration") })
        #expect(ready == nil)
    }

    @Test("An unknown route does not hide local failure")
    func failedProbe() async {
        let network = NetworkServiceLinux(logger: .init(label: "test"))
        await network.prepareTranslator(lan: false)
        let ready = await network.translatorReady(
            readDefaults: { _ in throw CancellationError() },
            checkLocal: { $0.translatorStatus = .failed("Tunnel failed") },
            apply: { _ in Issue.record("Unexpected reconfiguration") })
        #expect(ready == false)
    }
}

extension NetworkServiceLinux {
    fileprivate func recordPlacement(_ site: DesiredSiteUplink, network: UUID) {
        siteUplink = site
        _ = networkGenerationLedger.accept(networkID: network, generation: 2)
    }

    fileprivate func prepareTranslator(lan: Bool) {
        var site = DesiredSiteUplink(
            type: lan ? .lan : .bgp, gatewayCIDR: "192.0.2.1/24", addressPools: [], gatewayHosts: [])
        site.translation.managed = true
        site.translation.runTranslator = true
        siteUplink = site
        hostUplinkBridge = "br-ex"
        translatorLinks = ["eth0"]
        translatorStatus = .ready
    }

    fileprivate func sample(_ routes: String, recovery: HostUplinkStatus? = nil) async -> Bool? {
        await translatorReady(
            readDefaults: { _ in routes },
            checkLocal: { _ in },
            apply: { network in
                guard let recovery else {
                    Issue.record("Unexpected reconfiguration")
                    return
                }
                network.isTranslatorWaitingForRoute = false
                network.translatorStatus = recovery
            })
    }
}
#endif
