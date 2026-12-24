import Logging
import StratoShared
import Testing

@testable import StratoAgentCore

@Suite("Host uplink plan")
struct HostUplinkPlanTests {
    typealias State = HostUplinkState

    private let target = HostUplinkTarget(bridge: "br-ex", physnet: "physnet-strato", interface: "eth1")

    private func state(
        _ externalIDs: [String: String] = [:], bridges: [State.Bridge] = [],
        devices: [String: State.Device] = ["eth1": .init()]
    ) -> State {
        State(externalIDs: externalIDs, bridges: bridges, devices: devices)
    }

    /// The host after the agent has set up `eth1` on a bridge of its own.
    private func connected(
        card: State.Device = .init(users: []), was before: String = "up", error: String? = nil,
        externalIDs: [String: String] = [:], extraPorts: [State.Port] = []
    ) -> State {
        state(
            externalIDs.merging([
                "ovn-bridge-mappings": "physnet-strato:br-ex", HostUplinkPlan.mappingKey: "physnet-strato:br-ex",
                "ovn-monitor-all": "true", HostUplinkPlan.monitorAllKey: "true",
            ]) { given, _ in given },
            bridges: [
                .init(
                    name: "br-ex", externalIDs: [HostUplinkPlan.bridgeKey: "true"],
                    ports: [
                        .init(name: "br-ex", interfaces: [.init(name: "br-ex", type: "internal")]),
                        .init(
                            name: "patch-ln", externalIDs: ["ovn-localnet-port": "ln"],
                            interfaces: [.init(name: "patch-ln", type: "patch")]),
                        .init(
                            name: "eth1", externalIDs: [HostUplinkPlan.cardKey: before],
                            interfaces: [.init(name: "eth1", error: error)]),
                    ] + extraPorts)
            ],
            devices: ["eth1": card, "br-ex": .init()])
    }

    private func commands(_ plan: HostUplinkPlan) -> [String] {
        plan.commands.map { $0.joined(separator: " ") }
    }

    // MARK: - Setting up

    @Test("A bare host gets the bridge, the mapping, monitor-all and its card")
    func setsUpBareHost() {
        let plan = HostUplinkPlan(target: target, state: state(devices: ["eth1": .init(isUp: false)]))
        #expect(plan.problem == nil)
        #expect(
            commands(plan) == [
                "set open_vswitch . external_ids:ovn-bridge-mappings=physnet-strato:br-ex",
                "set open_vswitch . external_ids:strato-uplink-mapping=physnet-strato:br-ex",
                "set open_vswitch . external_ids:ovn-monitor-all=true",
                "set open_vswitch . external_ids:strato-uplink-monitor-all=true",
                "--may-exist add-br br-ex -- set bridge br-ex external_ids:strato-uplink-bridge=true",
                "add-port br-ex eth1 -- set port eth1 external_ids:strato-uplink-card=down",
            ])
        #expect(plan.cardsUp == ["eth1"] && plan.cardsDown.isEmpty)
    }

    @Test("A host that is set up stays as it is")
    func isIdempotent() {
        let plan = HostUplinkPlan(target: target, state: connected())
        #expect(plan.isEmpty && plan.problem == nil)
        // A reboot leaves the card on the bridge, but down.
        #expect(HostUplinkPlan(target: target, state: connected(card: .init(isUp: false))).cardsUp == ["eth1"])
    }

    @Test(
        "A card that the host uses is never attached",
        arguments: [
            (State.Device(addresses: ["192.0.2.5"]), "carries this host's address 192.0.2.5"),
            (.init(users: ["bond0"]), "in use by bond0"),
            (.init(routes: ["default"]), "routes default through"),
            (.init(isLoopback: true), "not a network card"),
            (nil, "does not exist"),
        ] as [(State.Device?, String)])
    func refusesCardInUse(card: State.Device?, reason: String) {
        let plan = HostUplinkPlan(target: target, state: state(devices: card.map { ["eth1": $0] } ?? [:]))
        #expect(plan.problem?.contains(reason) == true)
        #expect(!commands(plan).contains { $0.contains("add-port") } && plan.cardsUp.isEmpty)
        // The rest is there for a card that an operator attaches.
        #expect(plan.commands.count == 5)
    }

    @Test("A card that gets an address later goes back to the host, and stays up")
    func releasesCardWithAddress() {
        let plan = HostUplinkPlan(
            target: target, state: connected(card: .init(addresses: ["192.0.2.5"]), was: "down"))
        #expect(commands(plan) == ["--if-exists del-port br-ex eth1"])
        #expect(plan.cardsDown.isEmpty)
        #expect(plan.problem?.contains("192.0.2.5") == true)
    }

    @Test("Open vSwitch's own error about the card is reported")
    func reportsOpenError() {
        let plan = HostUplinkPlan(target: target, state: connected(error: "could not open network device"))
        #expect(plan.isEmpty)
        #expect(plan.problem == "Open vSwitch can't use the network card eth1: could not open network device")
    }

    // MARK: - What an operator set up

    @Test("A card and mapping from an operator are used and not marked")
    func keepsOperatorsSetup() {
        let card = State.Port(name: "bond0", interfaces: [.init(name: "eth1"), .init(name: "eth2")])
        let host = state(
            ["ovn-bridge-mappings": "other:br0,physnet-strato:br-ex", "ovn-monitor-all": "false"],
            bridges: [.init(name: "br-ex", ports: [card])], devices: ["eth1": .init(isUp: false)])
        for interface in ["eth1", nil] {
            let target = HostUplinkTarget(bridge: "br-ex", physnet: "physnet-strato", interface: interface)
            let plan = HostUplinkPlan(target: target, state: host)
            #expect(plan.isEmpty && plan.problem == nil)
        }
        #expect(HostUplinkPlan(target: nil, state: host).isEmpty)
    }

    @Test("A mapping to another bridge is followed without a configured bridge and reported with one")
    func respectsMappingToAnotherBridge() {
        let host = state(
            ["ovn-bridge-mappings": "physnet-strato:br-lan", "ovn-monitor-all": "true"],
            bridges: [.init(name: "br-lan", ports: [.init(name: "eth0", interfaces: [.init(name: "eth0")])])])
        let follows = HostUplinkPlan(
            target: .init(bridge: nil, physnet: "physnet-strato", interface: nil), state: host)
        #expect(follows.isEmpty && follows.problem == nil && follows.bridge == "br-lan")
        #expect(!follows.leavesHostAlone)

        let conflict = HostUplinkPlan(target: target, state: host)
        #expect(conflict.isEmpty)
        #expect(conflict.problem?.contains("already mapped to the bridge br-lan") == true)
        // Whatever routes VM traffic here stays, and so must the firewall.
        #expect(conflict.leavesHostAlone)
    }

    @Test("A bridge without a card is reported")
    func reportsMissingCard() {
        let plan = HostUplinkPlan(
            target: .init(bridge: "br-ex", physnet: "physnet-strato", interface: nil), state: state())
        #expect(plan.problem?.contains("br-ex has no network card") == true)
        let other = state(bridges: [.init(name: "br0", ports: [.init(name: "eth1", interfaces: [.init(name: "eth1")])])]
        )
        #expect(
            HostUplinkPlan(target: target, state: other).problem?.contains("already on the Open vSwitch bridge br0")
                == true)
    }

    @Test("A card that an operator attached counts while Open vSwitch can use one of its links")
    func reportsOperatorsBrokenCard() {
        let target = HostUplinkTarget(bridge: "br-ex", physnet: "physnet-strato", interface: nil)
        func problem(_ interfaces: State.Interface...) -> String? {
            let port = State.Port(name: "uplink", interfaces: interfaces)
            return HostUplinkPlan(target: target, state: state(bridges: [.init(name: "br-ex", ports: [port])])).problem
        }
        let broken = State.Interface(name: "eth1", error: "could not open network device eth1 (No such device)")
        #expect(problem(broken)?.hasPrefix("Open vSwitch can't use the network card eth1: could not open") == true)
        #expect(problem(broken, .init(name: "eth2")) == nil)
        // An operator's patch to the bridge that has the card.
        #expect(problem(.init(name: "to-lan", type: "patch")) == nil)
        #expect(problem(.init(name: "vlan5", type: "internal"))?.contains("no network card") == true)
    }

    // MARK: - Putting the host back

    @Test("Without a target everything the agent added goes, and an operator's mapping stays")
    func restoresHost() {
        let plan = HostUplinkPlan(
            target: nil,
            state: connected(was: "down", externalIDs: ["ovn-bridge-mappings": "other:br0,physnet-strato:br-ex"]))
        #expect(
            commands(plan) == [
                "--if-exists del-port br-ex eth1",
                "set open_vswitch . external_ids:ovn-bridge-mappings=other:br0",
                "remove open_vswitch . external_ids strato-uplink-mapping",
                "remove open_vswitch . external_ids ovn-monitor-all",
                "remove open_vswitch . external_ids strato-uplink-monitor-all",
                "--if-exists del-br br-ex",
            ])
        #expect(plan.cardsDown == ["eth1"] && plan.problem == nil)
        #expect(HostUplinkPlan(target: nil, state: state()).isEmpty)
    }

    @Test("A card that the host uses by now stays up, also when only a VLAN on it does")
    func keepsUsedCardUp() {
        for card in [
            State.Device(users: ["eth1.100"]), .init(addresses: ["192.0.2.5"]), .init(routes: ["198.51.100.0/24"]),
        ] {
            let plan = HostUplinkPlan(target: nil, state: connected(card: card, was: "down"))
            #expect(commands(plan).first == "--if-exists del-port br-ex eth1" && plan.cardsDown.isEmpty)
        }
    }

    @Test("The agent's bridge stays while something else uses it")
    func keepsBridgeInUse() {
        // `del-br` would delete an operator's ports with the bridge.
        let shared = ["", "internal", "patch"].map { type in
            let port = State.Port(name: "extra", interfaces: [.init(name: "extra", type: type)])
            return HostUplinkPlan(target: nil, state: connected(extraPorts: [port]))
        }
        let mapped = HostUplinkPlan(
            target: nil,
            state: connected(externalIDs: ["ovn-bridge-mappings": "other:br-ex,physnet-strato:br-ex"]))
        // The host's own use of the bridge, such as a VLAN `br-ex.100` on it.
        let used = [
            State.Device(users: ["br-ex.100"]), .init(addresses: ["192.0.2.5"]), .init(routes: ["198.51.100.0/24"]),
        ].map { bridge in
            let host = connected()
            return HostUplinkPlan(
                target: nil,
                state: State(
                    externalIDs: host.externalIDs, bridges: host.bridges, devices: ["eth1": .init(), "br-ex": bridge]))
        }
        for plan in shared + used + [mapped] {
            #expect(commands(plan).first == "--if-exists del-port br-ex eth1")
            #expect(!commands(plan).contains { $0.contains("del-br") })
        }
    }

    @Test("Another card or bridge in the configuration replaces what the agent added")
    func followsConfiguration() {
        let card = HostUplinkPlan(
            target: .init(bridge: "br-ex", physnet: "physnet-strato", interface: "eth2"),
            state: State(
                externalIDs: connected().externalIDs, bridges: connected().bridges,
                devices: ["eth1": .init(), "eth2": .init()]))
        #expect(
            commands(card) == [
                "--if-exists del-port br-ex eth1",
                "add-port br-ex eth2 -- set port eth2 external_ids:strato-uplink-card=up",
            ])

        let bridge = HostUplinkPlan(
            target: .init(bridge: "br-lan", physnet: "physnet-strato", interface: "eth1"),
            state: connected(was: "down"))
        #expect(bridge.problem == nil && bridge.cardsDown.isEmpty)
        #expect(commands(bridge).contains("--if-exists del-br br-ex"))
        #expect(
            commands(bridge).last == "add-port br-lan eth1 -- set port eth1 external_ids:strato-uplink-card=down")
    }

    // MARK: - Reading the host

    @Test("The kernel's view of a card leaves out link-local addresses and routes")
    func readsDevice() throws {
        let address = """
            [{"ifname":"eth1","flags":["BROADCAST","MULTICAST","UP","LOWER_UP"],"addr_info":[
              {"family":"inet","local":"192.0.2.5","prefixlen":24,"scope":"global"},
              {"family":"inet6","local":"2001:db8::5","prefixlen":64,"scope":"global","dynamic":true},
              {"family":"inet6","local":"fe80::1","prefixlen":64,"scope":"link"}]}]
            """
        let routes = [#"[{"dst":"default","gateway":"192.0.2.1"}]"#, #"[{"dst":"fe80::/64","protocol":"kernel"}]"#]
        #expect(
            try State.Device(addressJSON: address, routeJSON: routes, users: ["eth1.5"])
                == .init(addresses: ["192.0.2.5", "2001:db8::5"], routes: ["default"], users: ["eth1.5"]))
        #expect(
            try State.Device(
                addressJSON: #"[{"flags":["LOOPBACK"],"addr_info":[]}]"#, routeJSON: ["", "[]\n"], users: [])
                == .init(isUp: false, isLoopback: true))
    }

    @Test("The uplink counts as broken once every card on its bridge has lost its link")
    func lostLink() {
        func problem(_ interfaces: [State.Interface]) -> String? {
            State.Bridge(name: "br-ex", ports: interfaces.map { .init(name: $0.name, interfaces: [$0]) }).linkProblem
        }
        let internalPort = State.Interface(name: "br-ex", type: "internal", isLinkUp: false)
        #expect(problem([internalPort, .init(name: "eth1", isLinkUp: false)])?.contains("No link on eth1,") == true)
        let oneOfTwo = [State.Interface(name: "eth1", isLinkUp: false), .init(name: "eth2", isLinkUp: true)]
        #expect(problem([internalPort] + oneOfTwo) == nil)
        // Without a card, and when Open vSwitch doesn't say.
        #expect(problem([internalPort]) == nil)
        #expect(problem([.init(name: "eth1")]) == nil)
    }

    @Test("The status is disabled where no uplink is needed, and says what is wrong otherwise")
    func reportsStatus() async throws {
        for (status, expected) in [
            (HostUplinkStatus.notNeeded, (NodeDependencyDesiredState.disabled, nil)),
            (.ready, (.required, nil)), (.failed("no card"), (.required, "no card")),
        ] as [(HostUplinkStatus, (NodeDependencyDesiredState, String?))] {
            let manager = try NodeDependencyManager(
                modules: [SiteUplinkDependencyModule { status }], logger: Logger(label: "test"))
            await manager.refresh()
            let observation = try #require(await manager.refresh().first)
            #expect(observation.id == .siteUplink && observation.desiredState == expected.0)
            #expect(observation.optionalReason?.message == expected.1)
            #expect((observation.functionalState == .unhealthy) == (expected.1 != nil))

            // Closed enum: only a control plane that agreed to it can read it.
            let known = [AgentProtocolCompatibility.siteUplinkDependency]
            #expect(NodeDependencyObservation.reportable([observation], agreedCapabilities: known).count == 1)
            #expect(
                NodeDependencyObservation.reportable(
                    [observation], agreedCapabilities: [AgentProtocolCompatibility.hostRuntimeDependencies]
                ).isEmpty)
            #expect(NodeDependencyObservation.reportable([observation], agreedCapabilities: nil).isEmpty)
        }
    }

    // MARK: - What asks for an uplink

    @Test("Site settings, [ovn_uplink] or a card in [host_uplink] ask for an uplink")
    func targets() throws {
        let site = DesiredSiteUplink(
            type: .lan, gatewayCIDR: "203.0.113.1/24", addressPools: [], gatewayHosts: [])
        #expect(try HostUplinkTarget(site: nil, configured: nil, host: nil) == nil)
        #expect(try HostUplinkTarget(site: nil, configured: nil, host: .init(links: [])) == nil)
        #expect(
            try HostUplinkTarget(site: site, configured: nil, host: nil)
                == .init(bridge: nil, physnet: "physnet-strato", interface: nil))
        #expect(try HostUplinkTarget(site: nil, configured: nil, host: .init(interface: "eth1")) == target)
        #expect(
            try HostUplinkTarget(
                site: nil, configured: .init(externalCIDR: "203.0.113.2/24", bridge: "br0", physnet: "p"), host: nil)
                == .init(bridge: "br0", physnet: "p", interface: nil))

        var unknown = site
        unknown.uplinkType = .unspecified
        #expect(throws: SiteUplinkError.unsupportedType(.unspecified)) {
            try HostUplinkTarget(site: unknown, configured: nil, host: nil)
        }
    }
}
