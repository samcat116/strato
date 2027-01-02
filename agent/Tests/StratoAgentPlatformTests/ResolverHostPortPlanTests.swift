import Foundation
import StratoShared
import Testing

@testable import StratoAgentCore

/// The resolver's foot in the **host** namespace (STR-40, ADR 0008).
///
/// Asserted at the argv level for a sharper reason than the metadata plan's.
/// This one programs rules in the *host's* policy table: getting a namespace
/// wrong costs one network, getting a rule wrong here can put tenant traffic
/// into the hypervisor's own routing. That is the blast radius ADR 0003 rejected
/// and ADR 0008 accepts with mitigations, and mitigations that are not tested
/// are decoration.
@Suite("Resolver Host Port Plan")
struct ResolverHostPortPlanTests {

    private let networkId = UUID(uuidString: "3F2504E0-4F89-11D3-9A0C-0305E82C3301")!
    private let addresses = ["169.254.1.0", "fd00:ec2:1::100"]

    private func plan(_ addresses: [String]? = nil, ratePPS: Int = 0) -> ResolverHostPortPlan {
        ResolverHostPortPlan.plan(
            networkId: networkId, addresses: addresses ?? self.addresses, ipBinaryPath: "/sbin/ip",
            sysctlBinaryPath: "/sbin/sysctl", tcBinaryPath: "/sbin/tc", bridge: "br-int",
            ovsTimeoutSeconds: 10, ratePPS: ratePPS)
    }

    private func argv(_ commands: [NetnsCommand]) -> [String] {
        commands.map { ([$0.executable] + $0.arguments).joined(separator: " ") }
    }

    // MARK: - Identity

    @Test("The interface is distinguishable from the metadata foot at a glance")
    func interfaceNaming() {
        // This one shows up in the *host's* `ip link`, beside VM TAPs and the
        // operator's own devices, so telling it apart matters more than it did
        // for a device tucked inside a namespace.
        let plan = plan()
        #expect(plan.interfaceName.hasPrefix("rsv"))
        #expect(plan.interfaceName.count == 15)
        #expect(plan.interfaceName != chassisServiceInterfaceName(networkId: networkId.uuidString))
        #expect(plan.logicalPortName == OVNNaming.resolverPortName(networkId: networkId))
        #expect(plan.logicalPortName != OVNNaming.serviceLocalPortName(networkId: networkId))
    }

    @Test("The OVS attach claims the resolver port and marks the interface as ours")
    func ovsAttach() {
        let attach = plan().ovsAttach.joined(separator: " ")
        #expect(attach.contains("type=internal"))
        #expect(attach.contains("external_ids:iface-id=\(plan().logicalPortName)"))
        #expect(attach.contains("external_ids:strato-managed=true"))
        // A distinct role, so observation never confuses the two feet — they sit
        // on the same bridge with the same managed marker.
        #expect(attach.contains("external_ids:strato-role=resolver"))
        #expect(attach.contains("external_ids:strato-network-id=\(networkId.uuidString.lowercased())"))
        #expect(attach.contains("external_ids:strato-resolver-addresses=169.254.1.0,fd00:ec2:1::100"))
    }

    @Test("Open vSwitch is asked for the same MAC address that OVN tells the guests")
    func ovsHoldsTheMAC() {
        // `ip link set` alone loses to udev, which can write its own address
        // after it (#2392).
        let plan = plan()
        #expect(plan.ovsAttach.contains(#"mac="02:03:3f:25:04:e0""#))
        #expect(
            argv(plan.setup).contains("/sbin/ip link set dev \(plan.interfaceName) address 02:03:3f:25:04:e0"))
    }

    @Test("The MAC namespace is disjoint from every other derived MAC")
    func macNamespace() {
        #expect(OVNNaming.resolverPortMAC(networkId: networkId).hasPrefix("02:03:"))
        #expect(
            OVNNaming.resolverPortMAC(networkId: networkId)
                != OVNNaming.serviceLocalPortMAC(networkId: networkId))
    }

    // MARK: - Isolation

    @Test("Forwarding is disabled on both families")
    func forwardingIsOff() {
        // The one mitigation that turns a routing bug into a dropped packet
        // rather than a cross-tenant leak: without it the host could route
        // between two tenant networks it happens to have feet in, which is the
        // failure ADR 0003 named when it rejected this shape.
        let lines = argv(plan().setup)
        let device = plan().interfaceName
        #expect(lines.contains("/sbin/sysctl -w net.ipv4.conf.\(device).forwarding=0"))
        #expect(lines.contains("/sbin/sysctl -w net.ipv6.conf.\(device).forwarding=0"))
        #expect(!lines.contains { $0.contains("/sbin/ip sysctl") })
    }

    @Test("The host forwards no IPv6 packet from here, even while it forwards others")
    func ipv6IsIsolated() throws {
        // `forwarding=0` on the device doesn't do that for IPv6: the kernel goes by
        // the host-wide setting, which a routed site turns on (STR-441).
        let device = plan().interfaceName
        let lines = argv(plan().setup)
        let removal = try #require(lines.firstIndex(of: "/sbin/ip -6 rule del iif \(device) priority 100 prohibit"))
        let rule = try #require(lines.firstIndex(of: "/sbin/ip -6 rule add iif \(device) priority 100 prohibit"))
        let address = try #require(
            lines.firstIndex { $0.contains("-6") && $0.contains("addr") || $0.contains("nodad") })
        #expect(removal < rule && rule < address)

        let teardown = ResolverHostPortPlan.teardownPlan(
            networkId: networkId, interfaceName: device, addresses: addresses, ipBinaryPath: "/sbin/ip",
            bridge: "br-int", ovsTimeoutSeconds: 10)
        #expect(argv(teardown.commands).contains("/sbin/ip -6 rule del iif \(device) priority 100 prohibit"))
    }

    @Test("Reverse-path filtering is loose, not strict")
    func reversePathFilteringIsLoose() {
        // Strict would drop every query: a guest's packet arrives with a tenant
        // source this interface has no route for in the main table. Loose still
        // rejects a source no interface could reach.
        let device = plan().interfaceName
        #expect(argv(plan().setup).contains("/sbin/sysctl -w net.ipv4.conf.\(device).rp_filter=2"))
    }

    @Test("The host does not answer ARP here for addresses on its other interfaces")
    func arpIsScopedToThisInterface() {
        // The default `arp_ignore=0` answers any ARP arriving on any interface
        // for any local address — so without this, one ARP from a guest would
        // put the hypervisor's own management address inside a tenant L2
        // domain, and traffic to it would be delivered locally regardless of
        // `forwarding=0`. `arp_announce=2` is the outbound half.
        let lines = argv(plan().setup)
        let device = plan().interfaceName
        #expect(lines.contains("/sbin/sysctl -w net.ipv4.conf.\(device).arp_ignore=1"))
        #expect(lines.contains("/sbin/sysctl -w net.ipv4.conf.\(device).arp_announce=2"))
    }

    @Test("Router Advertisements from a tenant network are ignored")
    func routerAdvertisementsAreIgnored() {
        // A guest can emit RAs. A host that accepted them from inside a tenant
        // network would take routes — and a default gateway — from it.
        let device = plan().interfaceName
        #expect(argv(plan().setup).contains("/sbin/sysctl -w net.ipv6.conf.\(device).accept_ra=0"))
    }

    @Test("The sysctls tolerate a kernel that does not expose them")
    func sysctlsAreTolerant() {
        // A missing knob costs the mitigation, not the resolver — and the setup
        // runs fail-fast, so an untolerated failure would roll back the whole
        // foot and leave the network with no resolver at all.
        for command in plan().setup where command.executable == "/sbin/sysctl" {
            #expect(!command.tolerated.isEmpty)
        }
    }

    // MARK: - Policy routing

    @Test("Replies are routed by a table keyed on this network's own address")
    func policyRoutingIsPerNetwork() {
        // This is what replaces the namespace's default route. A reply leaves
        // from this network's address toward a guest whose 10.0.0.5 may exist on
        // three other switches, so the main table has no correct answer. Keying
        // on the *source* works because that address is unique per network.
        let device = plan().interfaceName
        let table = ResolverHostPortPlan.routingTable(networkId: networkId, address: "169.254.1.0")
        #expect(table != nil)
        let lines = argv(plan().setup)
        #expect(
            lines.contains(
                "/sbin/ip route replace default dev \(device) src 169.254.1.0 table \(table!)"))
        #expect(lines.contains("/sbin/ip rule add from 169.254.1.0 table \(table!)"))
        #expect(
            lines.contains(
                "/sbin/ip -6 route replace default dev \(device) src fd00:ec2:1::100 table \(table!)"))
        #expect(lines.contains("/sbin/ip -6 rule add from fd00:ec2:1::100 table \(table!)"))
    }

    @Test("Two networks get different routing tables")
    func tablesAreDistinct() {
        let one = ResolverHostPortPlan.routingTable(networkId: networkId, address: "169.254.1.0")
        let two = ResolverHostPortPlan.routingTable(networkId: UUID(), address: "169.254.1.1")
        #expect(one != nil && two != nil)
        #expect(one != two)
    }

    @Test("The table id is derived from the address, well clear of the reserved ones")
    func tableIdIsSafe() {
        // 253/254/255 are `default`/`main`/`local`. Colliding with one of those
        // would not fail — it would silently merge this network's routes into
        // the host's own table, which is the worst available outcome.
        for address in ["169.254.1.0", "169.254.254.255"] {
            let table = ResolverHostPortPlan.routingTable(networkId: networkId, address: address)
            #expect(table != nil)
            #expect(table! > 255)
        }
    }

    @Test("A rule is deleted before it is added, so retries do not stack")
    func rulesDoNotStack() {
        // `ip rule add` happily creates duplicates, and setup re-runs on every
        // retry and after every agent restart — so without the delete the host's
        // policy table would gain one rule per attempt, forever.
        let lines = argv(plan().setup)
        let addIndex = lines.firstIndex { $0.contains("rule add from 169.254.1.0") }
        let delIndex = lines.firstIndex { $0.contains("rule del from 169.254.1.0") }
        #expect(addIndex != nil && delIndex != nil)
        #expect(delIndex! < addIndex!)
        // And the delete tolerates there being nothing to delete, which is the
        // common case on a first realize.
        let del = plan().setup.first { $0.arguments.contains("del") && $0.arguments.contains("rule") }
        #expect(del?.tolerates("RTNETLINK answers: No such file or directory") == true)
    }

    @Test("A v4-only network programs no v6 routing")
    func v4OnlyNetwork() {
        // An IPv6-less host never gets the ULA configured, so a rule naming it
        // would fail and roll back the whole foot.
        let lines = argv(plan(["169.254.1.0"]).setup)
        #expect(!lines.contains { $0.contains("-6") })
        #expect(lines.contains { $0.contains("rule add from 169.254.1.0") })
    }

    @Test("The addresses are added, v6 with nodad")
    func addressesAreAdded() {
        // `nodad` matters more here than in the namespace: DAD leaves the
        // address tentative for about a second, and one failed bind costs *every*
        // network on the host its resolver, because one process binds them all.
        let lines = argv(plan().setup)
        let device = plan().interfaceName
        #expect(lines.contains("/sbin/ip addr add 169.254.1.0/32 dev \(device)"))
        #expect(lines.contains("/sbin/ip addr add fd00:ec2:1::100/128 dev \(device) nodad"))
    }

    // MARK: - Teardown

    @Test("A port that kept its addresses can be set up again")
    func addressesAreRepeatable() {
        // Linux 7.0's texts. After a link flap the IPv4 address is still set
        // while the IPv6 one is gone, and the repair has to get past that.
        let adds = plan().setup.filter { $0.arguments.contains("addr") }
        #expect(adds.count == 2)
        #expect(adds.allSatisfy { $0.tolerates("RTNETLINK answers: File exists") })
        #expect(adds.allSatisfy { $0.tolerates("Error: ipv4: Address already assigned.") })
        #expect(adds.allSatisfy { $0.tolerates("Error: ipv6: address already assigned.") })
        #expect(adds.allSatisfy { !$0.tolerates("Cannot find device \"rsv0\"") })
    }

    @Test("Teardown removes the rules before the port that owns their addresses")
    func teardownOrder() {
        // Deleting the port destroys the device, and a rule naming an address on
        // a device that no longer exists is cleaned up by nothing — those
        // accumulate in the host's policy table, which is exactly the state this
        // design has to keep tidy.
        let removal = ResolverHostPortPlan.teardownPlan(
            networkId: networkId, interfaceName: "rsvdeadbeef123", addresses: addresses,
            ipBinaryPath: "/sbin/ip", bridge: "br-int", ovsTimeoutSeconds: 10)
        let lines = argv(removal.commands)
        #expect(lines.contains { $0.contains("rule del from 169.254.1.0") })
        #expect(lines.contains { $0.contains("-6 rule del from fd00:ec2:1::100") })
        #expect(lines.contains { $0.contains("route flush table") })
        #expect(removal.ovsDetach.last == "rsvdeadbeef123")
    }

    @Test("Teardown tolerates rules that are already gone")
    func teardownIsIdempotent() {
        let removal = ResolverHostPortPlan.teardownPlan(
            networkId: networkId, interfaceName: "rsvdeadbeef123", addresses: addresses,
            ipBinaryPath: "/sbin/ip", bridge: "br-int", ovsTimeoutSeconds: 10)
        for command in removal.commands {
            #expect(command.tolerates("RTNETLINK answers: No such file or directory"))
        }
    }

    // MARK: - Address parsing

    @Test("The routing table is recovered from the address, needing no second field")
    func indexRoundTrips() {
        for index in [NetworkResolverEndpoint.firstIndex, 1_000, NetworkResolverEndpoint.lastIndex] {
            let address = NetworkResolverEndpoint.address(forIndex: index)
            #expect(ResolverHostPortPlan.index(ofAddress: address) == index)
        }
    }

    @Test("An address outside the allocation range yields no table")
    func foreignAddressesRejected() {
        // Including the metadata address, which is link-local but not ours to
        // route for — and the reserved first/last /24 RFC 3927 sets aside.
        for address in ["169.254.169.254", "169.254.0.5", "169.254.255.1", "10.0.0.1", "nonsense"] {
            #expect(ResolverHostPortPlan.index(ofAddress: address) == nil, "\(address)")
        }
    }

    @Test("The address stamp round-trips")
    func addressStampRoundTrips() {
        #expect(ResolverHostPortPlan.parseAddresses("169.254.1.0,fd00:ec2:1::100") == addresses)
        #expect(ResolverHostPortPlan.parseAddresses(nil).isEmpty)
        #expect(ResolverHostPortPlan.parseAddresses("").isEmpty)
    }

    // MARK: - Rate limiting

    @Test("The ingress policer lands on the resolver's own interface")
    func policerIsOnTheResolverInterface() {
        // The regression this guards: before ADR 0008 the resolver shared the
        // metadata chassis namespace and `tc` there capped both services. The
        // move to the host namespace left the policer behind on an interface
        // DNS no longer traverses, so the one listener that serves every
        // network on the host — from the host's own namespace — had no cap at
        // all while the knob was still called `[resolver] rate_limit_pps`.
        let plan = plan(ratePPS: 1024)
        let lines = argv(plan.rateLimit?.commands ?? [])
        let device = plan.interfaceName

        #expect(lines.contains("/sbin/tc qdisc add dev \(device) handle ffff: ingress"))
        #expect(
            lines.contains(
                "/sbin/tc filter replace dev \(device) parent ffff: handle 0x1 prio 1 protocol all "
                    + "matchall action police pkts_rate 1024 pkts_burst 256 conform-exceed drop"))
    }

    @Test("A zero rate plans no policer at all")
    func policerOmittedWhenDisabled() {
        // 0 is how a host without `tc` — and an operator who wants no cap —
        // both arrive here.
        #expect(plan(ratePPS: 0).rateLimit == nil)
    }

    @Test("Nothing about the rate limit is part of the setup that rolls the port back")
    func rateLimitIsNotPartOfSetup() {
        // `setup` is executed fail-fast and a throw takes the whole foot down.
        // After a host restart that cost every network on the host its DNS for a
        // minute, because `tc` failed with a text nobody had listed as harmless
        // (STR-581).
        #expect(!argv(plan(ratePPS: 1024).setup).contains { $0.contains("/sbin/tc") })
    }
}

/// The diff for the host-namespace feet.
@Suite("Resolver Host Port Reconciler")
struct ResolverHostPortReconcilerTests {

    private let a = UUID(uuidString: "AAAAAAAA-0000-0000-0000-000000000001")!
    private let b = UUID(uuidString: "BBBBBBBB-0000-0000-0000-000000000002")!
    private let pair = ["169.254.1.0", "fd00:ec2:1::100"]

    private func observed(
        _ networkId: UUID, addresses: [String], isIntact: Bool = true
    ) -> ObservedResolverHostPort {
        ObservedResolverHostPort(
            networkId: networkId, interfaceName: "rsvaaaa00000000", addresses: addresses, isIntact: isIntact)
    }

    @Test("A network with no foot is realized")
    func realizesMissing() {
        #expect(
            ResolverHostPortReconciler.actions(desired: [a: pair], observed: [])
                == [.realize(networkId: a, addresses: pair)])
    }

    @Test("A converged foot needs nothing")
    func convergedNeedsNothing() {
        #expect(
            ResolverHostPortReconciler.actions(
                desired: [a: pair], observed: [observed(a, addresses: pair)]
            ).isEmpty)
    }

    @Test("A foot that a host restart left without its addresses is realized again")
    func lostStateRebuilds() {
        // Open vSwitch brings the port back with the stamp it had, so the
        // stamped addresses still match.
        #expect(
            ResolverHostPortReconciler.actions(
                desired: [a: pair, b: pair],
                observed: [observed(a, addresses: pair, isIntact: false), observed(b, addresses: pair)])
                == [.realize(networkId: a, addresses: pair)])
    }

    @Test("A foot built for a different pair is realized again")
    func movedAddressesRebuild() {
        // Realized rather than patched: the setup is idempotent, and the
        // alternative is a partial update that leaves the old address bound
        // while CoreDNS is told the new one.
        #expect(
            ResolverHostPortReconciler.actions(
                desired: [a: pair], observed: [observed(a, addresses: ["169.254.9.9"])])
                == [.realize(networkId: a, addresses: pair)])
    }

    @Test("A network no longer wanted is removed, with its observed addresses")
    func removesUnwanted() {
        // The *observed* pair, so teardown deletes the rules that actually
        // exist rather than the ones current desired state would imply.
        #expect(
            ResolverHostPortReconciler.actions(
                desired: [:], observed: [observed(b, addresses: ["169.254.9.9"])])
                == [
                    .remove(
                        networkId: b, interfaceName: "rsvaaaa00000000", addresses: ["169.254.9.9"])
                ])
    }

    @Test("A network desired with no addresses is a removal, not an empty realize")
    func emptyAddressesIsRemoval() {
        // The control plane withholds the pair for a network whose resolver it
        // has not allocated, and an interface with no addresses is one CoreDNS
        // would bind nothing on.
        #expect(
            ResolverHostPortReconciler.actions(
                desired: [b: []], observed: [observed(b, addresses: pair)])
                == [.remove(networkId: b, interfaceName: "rsvaaaa00000000", addresses: pair)])
    }

    @Test("Actions are deterministic across a replayed sync")
    func actionsAreOrdered() {
        let actions = ResolverHostPortReconciler.actions(desired: [b: pair, a: pair], observed: [])
        #expect(
            actions == [
                .realize(networkId: a, addresses: pair),
                .realize(networkId: b, addresses: pair),
            ])
    }
}

/// Whether a foot still has what it was built with. The JSON is what iproute2
/// 6.19 printed on Ubuntu 26.04.
@Suite("Resolver Host Network")
struct ResolverHostNetworkTests {
    private let networkId = UUID(uuidString: "3F2504E0-4F89-11D3-9A0C-0305E82C3301")!
    private let device = "rsv3f2504e04f89"
    private let pair = ["169.254.1.0", "fd00:ec2:1::100"]

    private func link(
        up: Bool = true, mac: String = "02:03:3f:25:04:e0", addresses: String
    ) -> String {
        """
        [{"ifindex":7,"ifname":"\(device)","flags":["BROADCAST","MULTICAST"\(up ? #","UP","LOWER_UP""# : "")],\
        "mtu":1500,"operstate":"UNKNOWN","link_type":"ether","address":"\(mac)",\
        "addr_info":[\(addresses)]}]
        """
    }
    private let bothAddresses = """
        {"family":"inet","local":"169.254.1.0","prefixlen":32,"scope":"global","label":"rsv3f2504e04f89"},\
        {"family":"inet6","local":"fd00:ec2:1::100","prefixlen":128,"scope":"global"},\
        {"family":"inet6","local":"fe80::3:3fff:fe25:4e0","prefixlen":64,"scope":"link"}
        """
    private func rules(_ source: String) -> String {
        """
        [{"priority":0,"src":"all","table":"local"},{"priority":32765,"src":"\(source)","table":"20256"},\
        {"priority":32766,"src":"all","table":"main"}]
        """
    }
    private func routes(_ source: String) -> String {
        """
        [{"dst":"default","dev":"\(device)","table":"20256","scope":"link","prefsrc":"\(source)","flags":[]},\
        {"dst":"default","gateway":"192.0.2.1","dev":"eth0","flags":[]}]
        """
    }

    private func isIntact(
        link: String? = nil, rules4: String? = nil, rules6: String? = nil, routes4: String? = nil,
        routes6: String? = nil, addresses: [String]? = nil
    ) throws -> Bool {
        try ResolverHostNetwork(
            addressJSON: link ?? self.link(addresses: bothAddresses),
            ruleJSON: rules4 ?? rules(pair[0]), ruleJSON6: rules6 ?? rules(pair[1]),
            routeJSON: routes4 ?? routes(pair[0]), routeJSON6: routes6 ?? routes(pair[1])
        ).isIntact(device, networkId: networkId, addresses: addresses ?? pair)
    }

    @Test("A foot with its addresses, rules and routes is intact")
    func complete() throws {
        #expect(try isIntact())
    }

    @Test("The device that Open vSwitch makes after a host restart is not")
    func afterHostRestart() throws {
        #expect(try !isIntact(link: link(up: false, addresses: ""), rules4: "[]", rules6: "", routes4: "", routes6: ""))
        #expect(try !isIntact(link: "[]"))
    }

    @Test("Losing any one part is noticed")
    func partlyLost() throws {
        let v4Only = #"{"family":"inet","local":"169.254.1.0","prefixlen":32,"scope":"global"}"#
        #expect(try !isIntact(link: link(up: false, addresses: bothAddresses)))
        #expect(try !isIntact(link: link(addresses: v4Only)))
        #expect(try !isIntact(rules4: "[]"))
        #expect(try !isIntact(rules6: "[]"))
        #expect(try !isIntact(routes4: "[]"))
        #expect(try !isIntact(routes6: "[]"))
    }

    @Test("A port that udev gave another MAC address is not intact")
    func foreignMAC() throws {
        // Everything else is in place, but the host drops what the guests send
        // (#2392).
        #expect(try !isIntact(link: link(mac: "8e:1b:5c:40:7d:12", addresses: bothAddresses)))
    }

    @Test("Rules and routes for something else don't count")
    func foreignRouting() throws {
        #expect(try !isIntact(rules4: rules("169.254.1.1")))
        #expect(try !isIntact(rules4: #"[{"priority":9,"src":"169.254.1.0","srclen":24,"table":"20256"}]"#))
        #expect(try !isIntact(rules4: #"[{"priority":9,"src":"169.254.1.0","table":"main"}]"#))
        #expect(try !isIntact(routes4: #"[{"dst":"default","dev":"eth0","table":"20256","flags":[]}]"#))
    }

    @Test("A host without IPv6 only needs the IPv4 half")
    func withoutIPv6() throws {
        let network = try ResolverHostNetwork(
            addressJSON: link(addresses: bothAddresses), ruleJSON: rules(pair[0]), ruleJSON6: nil,
            routeJSON: routes(pair[0]), routeJSON6: nil)
        #expect(network.isIntact(device, networkId: networkId, addresses: [pair[0]]))
        #expect(!network.isIntact(device, networkId: networkId, addresses: pair))
    }
}
