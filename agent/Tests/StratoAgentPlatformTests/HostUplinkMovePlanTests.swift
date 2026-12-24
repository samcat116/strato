import Foundation
import StratoAgentTestSupport
import StratoShared
import Testing

@testable import StratoAgentCore

/// Moving a host's only card onto the uplink bridge (STR-440). The move itself
/// needs root and a network to lose, so it is tested in virtual machines.
@Suite("Host uplink move plan")
struct HostUplinkMovePlanTests {
    private let netplan = """
        [Match]
        PermanentMACAddress=52:54:00:00:00:02
        Name=ens18

        [Link]
        MTUBytes=1400
        MACAddress=52:54:00:00:00:99

        [Network]
        DHCP=yes
        LinkLocalAddressing=ipv6
        Address=192.0.2.50/24

        [Route]
        Destination=198.51.100.0/24
        Gateway=192.0.2.1

        [Route]
        Destination=203.0.113.0/24
        Gateway=192.0.2.1
        """

    private func host(
        _ change: (inout HostUplinkMoveObservation) -> Void = { _ in }
    ) -> HostUplinkMoveObservation {
        var host = HostUplinkMoveObservation(
            card: NetworkdLink(
                name: "ens18", hardwareAddress: "52:54:00:00:00:99", mtu: 1400,
                networkFile: "/run/systemd/network/10-netplan-ens18.network",
                addressing: HostAddressing(
                    addresses: ["192.0.2.50/24"], routes: [.init(destination: "default", gateway: "192.0.2.1")]),
                dhcpIdentity: 0xe234_3f3e, dhcp6Identity: 0xe234_3f3e),
            configuration: [netplan], networkFiles: ["10-netplan-ens18.network", "80-container-host0.network"])
        change(&host)
        return host
    }

    private func refusal(_ change: (inout HostUplinkMoveObservation) -> Void) -> String {
        do {
            _ = try HostUplinkMovePlan(host(change), bridge: "br-ex")
            return ""
        } catch {
            return error.reasons.joined(separator: "\n")
        }
    }

    private func settings(_ file: HostUplinkMovePlan.File?) -> [String] {
        (file?.contents ?? "").split(separator: "\n").map(String.init).filter { !$0.hasPrefix("#") }
    }

    // MARK: - Files

    @Test("The bridge gets the card's configuration under the same DHCP identity")
    func copiesConfiguration() throws {
        let plan = try HostUplinkMovePlan(host(), bridge: "br-ex")
        let file = plan.files.first { $0.path == "/etc/systemd/network/05-strato-uplink-br-ex.network" }
        #expect(
            settings(file) == [
                "[Match]", "Name=br-ex",
                "[Link]", "MTUBytes=1400",
                "[Network]", "DHCP=yes", "LinkLocalAddressing=ipv6", "Address=192.0.2.50/24",
                "[Route]", "Destination=198.51.100.0/24", "Gateway=192.0.2.1",
                "[Route]", "Destination=203.0.113.0/24", "Gateway=192.0.2.1",
                "[DHCPv4]", "IAID=3795074878",
                "[DHCPv6]", "IAID=3795074878",
            ])
    }

    @Test("The card keeps its hardware settings and loses everything else")
    func stripsCard() throws {
        let plan = try HostUplinkMovePlan(host(), bridge: "br-ex")
        let file = plan.files.first { $0.path == "/etc/systemd/network/05-strato-uplink-ens18.network" }
        #expect(
            settings(file) == [
                "[Match]", "Name=ens18",
                "[Link]", "RequiredForOnline=no", "MTUBytes=1400", "MACAddress=52:54:00:00:00:99",
                "[Network]", "DHCP=no", "IPv6AcceptRA=no", "LinkLocalAddressing=no", "LLMNR=no", "MulticastDNS=no",
            ])
    }

    @Test("Drop-ins follow the file that they change")
    func includesDropIns() throws {
        let plan = try HostUplinkMovePlan(
            host { $0.configuration.append("[Match]\nName=ens18\n[Network]\n; a note\nDNS=192.0.2.53") },
            bridge: "br-ex")
        let lines = settings(plan.files.first)
        #expect(lines.suffix(6).prefix(2) == ["[Network]", "DNS=192.0.2.53"])
        #expect(!lines.contains("Name=ens18"))
    }

    @Test("At boot, the host waits for the bridge where it waited for the card")
    func waitsForBridge() throws {
        let dropIn = """
            [Unit]
            After=systemd-resolved.service

            [Service]
            ExecStart=
            ExecStart=/lib/systemd/systemd-networkd-wait-online -i ens18:degraded -i ens180
            ExecStart=/lib/systemd/systemd-networkd-wait-online --any -o routable --interface=ens18
            """
        let plan = try HostUplinkMovePlan(host { $0.waitOnlineUnit = [dropIn] }, bridge: "br-ex")
        #expect(plan.files.count == 3)
        #expect(
            settings(plan.files.last) == [
                "[Service]", "ExecStart=",
                "ExecStart=/lib/systemd/systemd-networkd-wait-online -i br-ex:degraded -i ens180",
                "ExecStart=/lib/systemd/systemd-networkd-wait-online --any -o routable --interface=br-ex",
            ])
        let written = Set(plan.files.map(\.path))
        #expect(written == Set(HostUplinkMovePlan.filePaths(card: "ens18", bridge: "br-ex")))
    }

    @Test("Wait commands that a later drop-in cleared stay cleared, and the unit's own one counts")
    func followsResets() throws {
        let wait = "/lib/systemd/systemd-networkd-wait-online"
        let unit = "[Service]\nExecStart=\(wait)"
        func commands(_ dropIns: String...) throws -> [String] {
            settings(
                try HostUplinkMovePlan(host { $0.waitOnlineUnit = [unit] + dropIns }, bridge: "br-ex").files.last)
        }
        #expect(
            try commands(
                "[Service]\nExecStart=\nExecStart=\(wait) -i ens18 -i ens19",
                "[Service]\nExecStart = \nExecStart=\(wait) -i ens18")
                == ["[Service]", "ExecStart=", "ExecStart=\(wait) -i br-ex"])
        #expect(
            try commands("[Service]\nExecStart=\(wait) -i ens18")
                == ["[Service]", "ExecStart=", "ExecStart=\(wait)", "ExecStart=\(wait) -i br-ex"])
    }

    @Test("A host that waits for any card needs no change at boot")
    func leavesWaitOnlineAlone() throws {
        let dropIn = "[Service]\nExecStart=\nExecStart=/lib/systemd/systemd-networkd-wait-online --any"
        #expect(try HostUplinkMovePlan(host { $0.waitOnlineUnit = [dropIn] }, bridge: "br-ex").files.count == 2)
    }

    // MARK: - Open vSwitch

    @Test("The bridge takes over the card's MAC address in the same transaction")
    func attaches() throws {
        let plan = try HostUplinkMovePlan(host(), bridge: "br-ex")
        #expect(plan.createsBridge)
        #expect(
            plan.attachArguments(moveID: "M").joined(separator: " ")
                == "--may-exist add-br br-ex -- set bridge br-ex other-config:hwaddr=\"52:54:00:00:00:99\" "
                + "external_ids:strato-uplink-move=M -- set interface br-ex mtu_request=1400 -- add-port br-ex ens18 "
                + "-- set port ens18 external_ids:strato-uplink-move=M")
    }

    @Test("Undoing removes only a bridge that the move created and nothing else uses")
    func detaches() throws {
        let created = try record(host())
        #expect(
            created.detachArguments(bridgeIsUnused: true).joined(separator: " ")
                == "--if-exists del-port br-ex ens18 -- --if-exists del-br br-ex")
        #expect(!created.detachArguments(bridgeIsUnused: false).contains("del-br"))

        let existing = try record(host { $0.bridge = .init(hardwareAddress: "02:00:00:00:00:01") })
        #expect(
            existing.detachArguments(bridgeIsUnused: true).joined(separator: " ")
                == "--if-exists del-port br-ex ens18 -- --if-exists remove bridge br-ex external_ids strato-uplink-move "
                + "-- --if-exists set bridge br-ex other-config:hwaddr=\"02:00:00:00:00:01\" "
                + "-- --if-exists clear interface br-ex mtu_request")
    }

    @Test("The agent leaves a moved card alone, with or without an uplink of its own")
    func agentKeepsMovedCard() {
        let state = HostUplinkState(
            externalIDs: [
                "ovn-bridge-mappings": "physnet-strato:br-ex", HostUplinkPlan.mappingKey: "physnet-strato:br-ex",
                "ovn-monitor-all": "true", HostUplinkPlan.monitorAllKey: "true",
            ],
            bridges: [
                .init(
                    name: "br-ex",
                    externalIDs: [HostUplinkPlan.bridgeKey: "true", HostUplinkMovePlan.moveKey: "M"],
                    ports: [
                        .init(name: "br-ex", interfaces: [.init(name: "br-ex", type: "internal")]),
                        .init(
                            name: "ens18", externalIDs: [HostUplinkMovePlan.moveKey: "M"],
                            interfaces: [.init(name: "ens18")]),
                    ])
            ],
            devices: ["ens18": .init(), "br-ex": .init(addresses: ["192.0.2.50"], routes: ["default"])])
        for interface in ["ens18", nil] {
            let plan = HostUplinkPlan(
                target: .init(bridge: "br-ex", physnet: "physnet-strato", interface: interface), state: state)
            #expect(plan.isEmpty && plan.problem == nil)
        }
        let removal = HostUplinkPlan(target: nil, state: state)
        #expect(!removal.ovsArguments.contains("del-port") && !removal.ovsArguments.contains("del-br"))
    }

    // MARK: - Refusals

    @Test("Hosts that can't be moved safely are refused with the reason")
    func refuses() {
        #expect(refusal { $0.card.networkFile = nil }.contains("systemd-networkd doesn't manage ens18"))
        #expect(refusal { $0.card.state = "unmanaged" }.contains("systemd-networkd doesn't manage ens18"))
        #expect(refusal { $0.card.state = "configuring" }.contains("has not finished setting up ens18"))
        #expect(refusal { $0.card.isPhysicalCard = false }.contains("not a physical network card"))
        #expect(refusal { $0.card.addressing = .init() }.contains("has no address"))
        #expect(refusal { $0.card.foreign = ["the address 192.0.2.9"] }.contains("192.0.2.9 to ens18"))
        #expect(refusal { $0.cardUsers = ["vlan7"] }.contains("in use by vlan7"))
        #expect(refusal { $0.configuration.append("[Network]\nVLAN=vlan7") }.contains("uses VLAN"))
        #expect(refusal { $0.currentBridge = "br-lan" }.contains("already on the Open vSwitch bridge br-lan"))
        #expect(refusal { $0.networkFiles.insert("00-all.network") }.contains("reads 00-all.network before"))
        #expect(refusal { $0.networkFiles.insert("05-strato-uplink-br-ex.network") }.contains("earlier move"))
        #expect(refusal { $0.switchStartsAtBoot = false }.contains("does not start at boot"))
    }

    @Test("A bridge that is in use, or that would drop traffic, is refused")
    func refusesBridge() {
        #expect(refusal { $0.bridge = .init(ports: ["ens19": ""]) }.contains("already has ens19"))
        #expect(refusal { $0.bridge = .init(addresses: ["192.0.2.7/24"]) }.contains("already has 192.0.2.7/24"))
        #expect(refusal { $0.bridge = .init(hasController: true) }.contains("OpenFlow controller"))
        #expect(refusal { $0.bridge = .init(isFailSecure: true) }.contains("fail_mode secure"))
        #expect(refusal { $0.bridge = .init(ports: ["patch-ln": "patch"]) } == "")
    }

    // MARK: - Reading the host

    @Test("Reads addresses, routes, DNS and the DHCP identity from the host's tools")
    func readsLink() throws {
        let link = try NetworkdLink(
            name: "ens18",
            statusJSON: """
                {"Name":"ens18","Type":"ether","AdministrativeState":"configured",
                 "NetworkFile":"/run/systemd/network/10-netplan-ens18.network","NetworkFileDropins":[],
                 "DNS":[{"Family":2,"Address":[192,0,2,1],"ConfigSource":"DHCPv4"},
                        {"Family":10,"Address":[32,1,13,184,0,1,0,0,0,0,0,0,0,0,0,1],"ConfigSource":"NDisc"}],
                 "Addresses":[{"Address":[192,0,2,157],"ConfigSource":"DHCPv4"},
                              {"Address":[192,0,2,9],"ConfigSource":"foreign"},
                              {"Address":[32,1,13,184,0,1,0,0,0,0,0,0,0,0,0,170],"ConfigSource":"foreign"}],
                 "Routes":[{"Destination":[192,0,2,0],"DestinationPrefixLength":24,"Protocol":2,"Type":1,
                            "ConfigSource":"foreign"},
                           {"Destination":[10,0,0,0],"DestinationPrefixLength":8,"Protocol":3,"Type":1,
                            "ConfigSource":"foreign"}]}
                """,
            statusText: """
                            DHCPv4 Client ID: IAID:0xe2343f3e/DUID
                          DHCPv6 Client IAID: 0x1f
                """,
            addressJSON: """
                [{"ifname":"ens18","address":"52:54:00:00:00:02","mtu":1500,"addr_info":[
                  {"local":"192.0.2.157","prefixlen":24,"scope":"global"},
                  {"local":"192.0.2.9","prefixlen":32,"scope":"global"},
                  {"local":"2001:db8:1::aa","prefixlen":64,"scope":"global","temporary":true},
                  {"local":"2001:db8:1::bb","prefixlen":64,"scope":"global","tentative":true},
                  {"local":"fe80::5054:ff:fe00:2","prefixlen":64,"scope":"link"},{}]}]
                """,
            routeJSON: [
                """
                [{"dst":"default","gateway":"192.0.2.1","protocol":"dhcp"},
                 {"dst":"default","gateway":"192.0.2.1","table":"77"},
                 {"type":"local","dst":"192.0.2.157","table":"local"}]
                """,
                """
                [{"dst":"default","nexthops":[{"gateway":"fe80::1"},{"gateway":"fe80::2"}]},{"dst":"fe80::/64"}]
                """,
            ])
        #expect(link.isPhysicalCard && link.state == "configured" && link.hardwareAddress == "52:54:00:00:00:02")
        #expect(link.addressing.addresses == ["192.0.2.157/24", "192.0.2.9/32"])
        #expect(
            link.addressing.routes == [
                .init(destination: "default", gateway: "192.0.2.1"),
                .init(destination: "default", gateway: "192.0.2.1", table: "77"),
                .init(destination: "default", gateway: "fe80::1"), .init(destination: "default", gateway: "fe80::2"),
            ])
        #expect(link.addressing.dnsServers == ["192.0.2.1", "2001:db8:1::1"])
        #expect(link.addressing.gateways == ["192.0.2.1", "fe80::1", "fe80::2"])
        // The temporary address is the kernel's own, and so is the first route.
        #expect(link.foreign == ["the address 192.0.2.9", "the route to 10.0.0.0/8"])
        #expect(link.dhcpIdentity == 0xe234_3f3e && link.dhcp6Identity == 0x1f)
    }

    @Test("Names what a device lacks")
    func namesMissing() {
        let before = HostAddressing(
            addresses: ["192.0.2.50/24"], routes: [.init(destination: "default", gateway: "192.0.2.1", table: "77")],
            dnsServers: ["192.0.2.1"])
        #expect(before.missing(from: before) == nil)
        #expect(
            before.missing(from: .init(addresses: ["192.0.2.51/24"]))
                == "address 192.0.2.50/24; route default via 192.0.2.1 table 77; DNS server 192.0.2.1")
    }

    // MARK: - The saved move

    private func record(_ host: HostUplinkMoveObservation, id: String = "M") throws -> HostUplinkMoveRecord {
        HostUplinkMoveRecord(
            id: id, plan: try HostUplinkMovePlan(host, bridge: "br-ex"), sourceFiles: [],
            controlPlane: ("cp.example", 8443), needsConfirmation: true, checkSeconds: 60, confirmSeconds: 120,
            bootID: "boot")
    }

    @Test("A saved move survives, and a confirmation counts only for that move")
    func savesMove() throws {
        let directory = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let store = HostUplinkMoveStore(
            recordPath: "\(directory)/etc/move.json", runtimeDirectory: "\(directory)/run")
        #expect(try store.load() == nil)
        var move = try record(host())
        try store.save(move)
        #expect(try store.load() == move)

        #expect(!store.isConfirmed(move))
        try store.confirm(move)
        #expect(store.isConfirmed(move))
        #expect(!store.isConfirmed(try record(host(), id: "another")))

        let unresolved: [HostUplinkMoveRecord.Phase] = [
            .prepared, .moving, .awaitingConfirmation, .undoing, .undoFailed,
        ]
        for phase in unresolved {
            move.phase = phase
            #expect(move.isUnresolved)
        }
        for phase in [HostUplinkMoveRecord.Phase.confirmed, .undone] {
            move.phase = phase
            #expect(!move.isUnresolved)
        }
    }

    @Test("Only one process at a time may change the bridge", .enabled(if: geteuid() == 0))
    func locks() throws {
        let directory = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let store = HostUplinkMoveStore(
            recordPath: "\(directory)/move.json", runtimeDirectory: "\(directory)/run")
        var first = try store.lock()
        #expect(first != nil)
        #expect(try store.lock() == nil)
        first = nil
        #expect(try store.lock() != nil)
    }
}
