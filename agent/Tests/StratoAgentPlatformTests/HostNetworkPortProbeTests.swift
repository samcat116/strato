import Foundation
import StratoShared
import Testing

@testable import StratoAgentCore

@Suite("The network ports of a host")
struct HostNetworkPortProbeTests {
    /// A copy of the parts of sysfs that the probe reads.
    private final class Sysfs {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ports-\(UUID().uuidString)")
        var devices: URL { root.appendingPathComponent("class/net") }

        init() throws { try FileManager.default.createDirectory(at: devices, withIntermediateDirectories: true) }
        deinit { try? FileManager.default.removeItem(at: root) }

        func write(_ name: String, _ values: [String: String]) throws {
            for (entry, value) in values {
                let file = devices.appendingPathComponent("\(name)/\(entry)")
                try FileManager.default.createDirectory(
                    at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try "\(value)\n".write(to: file, atomically: true, encoding: .utf8)
            }
        }

        func link(_ entry: String, to target: String) throws {
            try FileManager.default.createSymbolicLink(
                atPath: devices.appendingPathComponent(entry).path, withDestinationPath: target)
        }

        /// A port of the card at `address`, such as `0000:05:00.0`.
        func addPort(_ name: String, card address: String, up: Bool = true, speed: String = "10000") throws {
            let card = root.appendingPathComponent("devices/pci0000:00/\(address)")
            try FileManager.default.createDirectory(at: card, withIntermediateDirectories: true)
            try "0x8086\n".write(to: card.appendingPathComponent("vendor"), atomically: true, encoding: .utf8)
            try "0x1572\n".write(to: card.appendingPathComponent("device"), atomically: true, encoding: .utf8)
            try FileManager.default.createSymbolicLink(
                atPath: card.appendingPathComponent("driver").path,
                withDestinationPath: "../../../bus/pci/drivers/i40e")
            try write(
                name,
                [
                    "type": "1", "carrier": up ? "1" : "0", "speed": up ? speed : "-1", "mtu": "1500",
                    "address": "02:00:5e:10:3a:10", "statistics/rx_bytes": "1000", "statistics/tx_bytes": "500",
                    "statistics/rx_errors": "2", "statistics/tx_errors": "1",
                ])
            try link("\(name)/device", to: card.path)
        }

        func probe() -> HostNetworkPortProbe {
            HostNetworkPortProbe(
                devices: devices.path, cardDatabases: [root.appendingPathComponent("pci.ids").path],
                connector: { _ in "fibre" })
        }
    }

    private func use(
        addresses: [(String, String)] = [], defaults: [String] = [], bridges: [String: String] = [:],
        uplink: Set<String> = [], tunnel: String? = nil
    ) -> HostNetworkUse {
        HostNetworkUse(
            routing: HostRouting(
                addresses: addresses.map { .init(device: $0.0, cidr: $0.1) },
                routes: defaults.map { .init(destination: "default", device: $0) }),
            bridges: bridges, uplinkDevices: uplink, tunnelAddress: tunnel)
    }

    @Test("A port has what its driver and card say")
    func describesPort() throws {
        let sysfs = try Sysfs()
        try sysfs.addPort("enp5s0f0", card: "0000:05:00.0")
        try """
        # A comment
        8085  Another vendor
        \t1572  Another card
        8086  Intel Corporation
        \t1571  Not this one
        \t1572  Ethernet Controller X710
        \t\t1028 0000  A variant
        """.write(to: sysfs.root.appendingPathComponent("pci.ids"), atomically: true, encoding: .utf8)
        var probe = sysfs.probe()

        let ports = probe.sample(use: use(addresses: [("enp5s0f0", "192.0.2.21/24")]))
        let port = try #require(ports?.first)

        #expect(port.name == "enp5s0f0")
        #expect(port.linkUp)
        #expect(port.speedMbps == 10_000)
        #expect(port.connector == "fibre")
        #expect(port.driver == "i40e")
        #expect(port.cardAddress == "0000:05:00")
        #expect(port.cardModel == "Intel Corporation Ethernet Controller X710")
        #expect(port.macAddress == "02:00:5e:10:3a:10")
        #expect(port.mtu == 1500)
        #expect(port.addresses.values == ["192.0.2.21/24"])
        #expect(port.errorCount == 3)
        #expect(!port.hasAttachedTo)
    }

    @Test("Only ports of cards count, by card and then by number")
    func listsPorts() throws {
        let sysfs = try Sysfs()
        try sysfs.addPort("enp5s0f10", card: "0000:05:00.1")
        try sysfs.addPort("enp5s0f2", card: "0000:05:00.0")
        try sysfs.addPort("enp3s0", card: "0000:03:00.0", up: false)
        try sysfs.addPort("enp5s0f0v0", card: "0000:05:02.0")
        try sysfs.write("enp5s0f0v0", ["device/physfn/vendor": "0x8086"])
        try sysfs.write("lo", ["type": "772"])
        try sysfs.write("br-ex", ["type": "1", "carrier": "1"])
        var probe = sysfs.probe()

        let sample = probe.sample(use: nil)
        let ports = try #require(sample)

        #expect(ports.map(\.name) == ["enp3s0", "enp5s0f2", "enp5s0f10"])
        #expect(ports.map(\.linkUp) == [false, true, true])
        #expect(!ports[0].hasSpeedMbps)
        // Without the host's addresses, nothing is said about them.
        #expect(ports.allSatisfy { !$0.hasAddresses })
    }

    @Test("At a LAN site, the bridge's card carries VM traffic")
    func findsUplinkOnBridge() throws {
        let sysfs = try Sysfs()
        try sysfs.addPort("enp5s0f0", card: "0000:05:00.0")
        try sysfs.addPort("enp5s0f1", card: "0000:05:00.1")
        try sysfs.link("enp5s0f0/master", to: "../ovs-system")
        var probe = sysfs.probe()

        let sample = probe.sample(
            use: use(
                addresses: [("enp5s0f1", "192.0.2.21/24")], defaults: ["enp5s0f1"],
                bridges: ["enp5s0f0": "br-ex", "br-ex": "br-ex"], uplink: ["br-ex"], tunnel: "192.0.2.21"))
        let ports = try #require(sample)

        #expect(ports.map(\.carriesVmUplink) == [true, false])
        #expect(ports.map(\.carriesTunnels) == [false, true])
        #expect(ports.map(\.carriesDefaultRoute) == [false, true])
        #expect(ports[0].attachedTo == "br-ex")
    }

    @Test("Both ports of a bond below a VLAN carry the host's traffic")
    func looksBelowBond() throws {
        let sysfs = try Sysfs()
        for (index, name) in ["enp5s0f0", "enp5s0f1"].enumerated() {
            try sysfs.addPort(name, card: "0000:05:00.\(index)")
            try sysfs.link("\(name)/master", to: "../bond0")
            try sysfs.write("bond0", ["type": "1", "lower_\(name)/type": "1"])
        }
        try sysfs.write("bond0.20", ["type": "1", "lower_bond0/type": "1"])
        var probe = sysfs.probe()

        let sample = probe.sample(
            use: use(addresses: [("bond0.20", "192.0.2.21/24")], defaults: ["bond0.20"], tunnel: "192.0.2.21"))
        let ports = try #require(sample)

        #expect(ports.map(\.carriesTunnels) == [true, true])
        #expect(ports.map(\.carriesDefaultRoute) == [true, true])
        #expect(ports.map(\.attachedTo) == ["bond0", "bond0"])
    }

    @Test("Tunnels to a loopback address use every upstream link")
    func followsLoopbackAddress() throws {
        let sysfs = try Sysfs()
        try sysfs.addPort("enp5s0f0", card: "0000:05:00.0")
        try sysfs.addPort("enp5s0f1", card: "0000:05:00.1")
        try sysfs.addPort("enp3s0", card: "0000:03:00.0")
        var probe = sysfs.probe()

        let sample = probe.sample(
            use: use(
                addresses: [("lo", "192.0.2.70/32")], defaults: ["enp5s0f0", "enp5s0f1"],
                uplink: ["enp5s0f0", "enp5s0f1"], tunnel: "192.0.2.70"))
        let ports = try #require(sample)

        #expect(ports.map(\.carriesTunnels) == [false, true, true])
        #expect(ports.map(\.carriesVmUplink) == [false, true, true])
    }

    @Test("Traffic is the average since the last sample")
    func measuresTraffic() throws {
        let sysfs = try Sysfs()
        try sysfs.addPort("enp5s0f0", card: "0000:05:00.0")
        var probe = sysfs.probe()
        let start = ContinuousClock.now

        let firstSample = probe.sample(use: nil, at: start)
        try sysfs.write("enp5s0f0", ["statistics/rx_bytes": "31000", "statistics/tx_bytes": "500"])
        let secondSample = probe.sample(use: nil, at: start + .seconds(15))
        try sysfs.write("enp5s0f0", ["statistics/rx_bytes": "10", "statistics/tx_bytes": "1000"])
        let afterResetSample = probe.sample(use: nil, at: start + .seconds(30))

        let first = try #require(firstSample?.first)
        let second = try #require(secondSample?.first)
        let afterReset = try #require(afterResetSample?.first)
        #expect(!first.hasReceivedBitsPerSecond)
        #expect(second.receivedBitsPerSecond == 16_000)
        #expect(second.hasSentBitsPerSecond && second.sentBitsPerSecond == 0)
        #expect(!afterReset.hasReceivedBitsPerSecond)
    }

    @Test("A host without sysfs reports nothing")
    func needsSysfs() {
        var probe = HostNetworkPortProbe(devices: "/nonexistent")
        let sample = probe.sample(use: nil)
        #expect(sample == nil)
    }
}
