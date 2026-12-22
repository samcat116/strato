import Foundation
import Testing

@testable import StratoAgentCore

@Suite("OVN Chassis Bootstrap Tests")
struct OVNChassisBootstrapTests {

    // MARK: - external_ids parsing

    @Test("Parses ovs-vsctl external_ids output with bare and quoted values")
    func parseExternalIDs() {
        let raw = """
            {hostname=strato-dev, ovn-remote="unix:/var/run/ovn/ovnsb_db.sock", rundir="/var/run/openvswitch", system-id="4b0e...abc"}
            """
        let parsed = OVNChassisBootstrap.parseExternalIDs(raw)
        #expect(parsed["hostname"] == "strato-dev")
        #expect(parsed["ovn-remote"] == "unix:/var/run/ovn/ovnsb_db.sock")
        #expect(parsed["rundir"] == "/var/run/openvswitch")
        #expect(parsed["system-id"] == "4b0e...abc")
    }

    @Test("Parses empty and malformed external_ids maps")
    func parseExternalIDsEdgeCases() {
        #expect(OVNChassisBootstrap.parseExternalIDs("{}").isEmpty)
        #expect(OVNChassisBootstrap.parseExternalIDs("").isEmpty)
        #expect(OVNChassisBootstrap.parseExternalIDs("ovs-vsctl: no row found").isEmpty)
    }

    @Test("Quoted values may contain commas, spaces, and escapes")
    func parseExternalIDsQuoting() {
        let raw = #"{note="a, b \"c\"", plain=x}"#
        let parsed = OVNChassisBootstrap.parseExternalIDs(raw)
        #expect(parsed["note"] == #"a, b "c""#)
        #expect(parsed["plain"] == "x")
    }

    // MARK: - route source IP parsing

    @Test("Extracts the preferred source IP from ip -j route get output")
    func parseRouteSourceIP() {
        let json = """
            [{"dst":"1.1.1.1","gateway":"192.168.1.1","dev":"eth0","prefsrc":"192.168.1.10","flags":[],\
            "uid":0,"cache":[]}]
            """
        #expect(OVNChassisBootstrap.parseRouteSourceIP(json) == "192.168.1.10")
    }

    @Test("Route parse returns nil for missing prefsrc or invalid JSON")
    func parseRouteSourceIPEdgeCases() {
        #expect(OVNChassisBootstrap.parseRouteSourceIP("[]") == nil)
        #expect(OVNChassisBootstrap.parseRouteSourceIP(#"[{"prefsrc":null,"unknown":true}]"#) == nil)
        #expect(OVNChassisBootstrap.parseRouteSourceIP(#"[{"prefsrc":42}]"#) == nil)
        #expect(OVNChassisBootstrap.parseRouteSourceIP(#"[{"dst":"1.1.1.1","dev":"eth0"}]"#) == nil)
        #expect(OVNChassisBootstrap.parseRouteSourceIP("not json") == nil)
    }

    // MARK: - stable IPv6 source selection (STR-384)

    /// `ip -j -6 addr show scope global` as iproute2 6.19 prints it on a link
    /// with privacy extensions on, including the empty object it leaves for the
    /// link-local address its scope filter dropped.
    private static func addresses(_ entries: String...) -> String {
        """
        [{},{"ifindex":2,"ifname":"eth0","flags":["BROADCAST","UP","LOWER_UP"],"mtu":1500,\
        "addr_info":[\(entries.joined(separator: ",")),{}]}]
        """
    }

    private static func address(_ local: String, _ flags: String...) -> String {
        let flags = flags.map { #","\#($0)":true"# }.joined()
        return #"{"family":"inet6","local":"\#(local)","prefixlen":64,"scope":"global"\#(flags)}"#
    }

    private static let temporary = "2001:db8:1:0:dc78:cba2:aa71:a1b2"

    @Test("A stable source address is used as the kernel chose it")
    func stableSourceIsKept() {
        let json = Self.addresses(
            Self.address("2001:db8:1::9"), Self.address("2001:db8:1::5", "dynamic", "mngtmpaddr"))
        #expect(
            OVNChassisBootstrap.stableIPv6Source(preferred: "2001:db8:1::5", addressesJSON: json) == "2001:db8:1::5")
    }

    @Test("A temporary privacy address is replaced by the stable one in its prefix")
    func temporarySourceIsReplaced() {
        let json = Self.addresses(
            Self.address("fd00:1::5"),
            Self.address("2001:db8:1::9", "deprecated", "dynamic"),
            Self.address(Self.temporary, "temporary", "dynamic"),
            Self.address("2001:db8:1::5", "dynamic", "mngtmpaddr"))
        #expect(OVNChassisBootstrap.stableIPv6Source(preferred: Self.temporary, addressesJSON: json) == "2001:db8:1::5")
    }

    @Test("A statically assigned address wins over an autoconfigured one in the same prefix")
    func staticAddressWins() {
        let json = Self.addresses(
            Self.address(Self.temporary, "temporary", "dynamic"),
            Self.address("2001:db8:1::5", "dynamic", "mngtmpaddr"),
            Self.address("2001:db8:1::10"))
        #expect(
            OVNChassisBootstrap.stableIPv6Source(preferred: Self.temporary, addressesJSON: json) == "2001:db8:1::10")
    }

    /// Peers that reach the global prefix may have no route to the others.
    @Test("A stable address in another prefix is not used in its place")
    func otherPrefixIsNotUsed() {
        let json = Self.addresses(
            Self.address("fd00:1::5"),
            Self.address("2001:db8:2::5"),
            Self.address(Self.temporary, "temporary", "dynamic"))
        #expect(OVNChassisBootstrap.stableIPv6Source(preferred: Self.temporary, addressesJSON: json) == nil)
    }

    @Test("No stable address on the link means no endpoint, not a temporary one")
    func noStableAddress() {
        let json = Self.addresses(
            Self.address(Self.temporary, "temporary", "dynamic"),
            Self.address("2001:db8:1::7", "tentative"),
            Self.address("2001:db8:1::8", "tentative", "dadfailed"))
        #expect(OVNChassisBootstrap.stableIPv6Source(preferred: Self.temporary, addressesJSON: json) == nil)
        // A source that isn't listed can't be shown to be stable.
        #expect(OVNChassisBootstrap.stableIPv6Source(preferred: "2001:db8:2::1", addressesJSON: json) == nil)
        #expect(OVNChassisBootstrap.stableIPv6Source(preferred: "2001:db8:2::1", addressesJSON: "not json") == nil)
    }

    // MARK: - plan

    private let freshHost = ["hostname": "node1", "rundir": "/var/run/openvswitch", "system-id": "host-uuid"]

    @Test("Fresh host with no OVN external_ids gets defaults plus the detected encap IP")
    func planFreshHost() {
        let plan = OVNChassisBootstrap.plan(
            config: OVNChassisConfig(),
            existing: freshHost,
            detectedEncapIP: "10.1.2.3",
            generatedSystemID: "gen-uuid")

        #expect(
            plan.settings == [
                OVNChassisBootstrap.Setting(key: "ovn-remote", value: OVNChassisBootstrap.defaultRemote),
                OVNChassisBootstrap.Setting(key: "ovn-encap-type", value: "geneve"),
                OVNChassisBootstrap.Setting(key: "ovn-encap-ip", value: "10.1.2.3"),
            ])
        #expect(!plan.encapIPUnresolved)
    }

    @Test("A fully configured chassis is left untouched")
    func planConfiguredHostIsNoop() {
        var existing = freshHost
        existing["ovn-remote"] = "tcp:10.0.0.1:6642"
        existing["ovn-encap-type"] = "geneve"
        existing["ovn-encap-ip"] = "10.0.0.5"

        let plan = OVNChassisBootstrap.plan(
            config: OVNChassisConfig(),
            existing: existing,
            detectedEncapIP: "192.168.9.9",
            generatedSystemID: "gen-uuid")

        #expect(plan.settings.isEmpty)
        #expect(!plan.encapIPUnresolved)
    }

    @Test("Disabled bootstrap leaves operator-owned chassis metadata unvalidated")
    func disabledBootstrapProducesNoPlan() {
        let plan = OVNChassisBootstrap.plan(
            config: OVNChassisConfig(
                encapIP: "10.0.0.5", encapType: "geneve",
                remote: "tcp:configured-central:6642", bootstrapEnabled: false),
            existing: [
                "system-id": "operator-host",
                "ovn-remote": "tcp:operator-central:6642",
                "ovn-encap-type": "vxlan",
                "ovn-encap-ip": "192.168.10.15",
            ],
            detectedEncapIP: nil,
            generatedSystemID: "dependency-health-probe")

        #expect(plan.settings.isEmpty)
        #expect(!plan.encapIPUnresolved)
    }

    @Test("Explicit agent config overrides drifted host values")
    func planExplicitConfigWins() {
        var existing = freshHost
        existing["ovn-remote"] = "unix:/var/run/ovn/ovnsb_db.sock"
        existing["ovn-encap-type"] = "geneve"
        existing["ovn-encap-ip"] = "127.0.0.1"

        let plan = OVNChassisBootstrap.plan(
            config: OVNChassisConfig(encapIP: "10.0.0.5", remote: "tcp:central:6642"),
            existing: existing,
            detectedEncapIP: nil,
            generatedSystemID: "gen-uuid")

        #expect(
            plan.settings == [
                OVNChassisBootstrap.Setting(key: "ovn-remote", value: "tcp:central:6642"),
                OVNChassisBootstrap.Setting(key: "ovn-encap-ip", value: "10.0.0.5"),
            ])
    }

    @Test("Explicit config matching the host produces no writes")
    func planExplicitConfigAlreadyApplied() {
        var existing = freshHost
        existing["ovn-remote"] = "tcp:central:6642"
        existing["ovn-encap-type"] = "vxlan"
        existing["ovn-encap-ip"] = "10.0.0.5"

        let plan = OVNChassisBootstrap.plan(
            config: OVNChassisConfig(encapIP: "10.0.0.5", encapType: "vxlan", remote: "tcp:central:6642"),
            existing: existing,
            detectedEncapIP: nil,
            generatedSystemID: "gen-uuid")

        #expect(plan.settings.isEmpty)
    }

    @Test("Missing system-id is replaced with the generated one")
    func planGeneratesSystemID() {
        let plan = OVNChassisBootstrap.plan(
            config: OVNChassisConfig(),
            existing: ["hostname": "node1"],
            detectedEncapIP: "10.1.2.3",
            generatedSystemID: "gen-uuid")

        #expect(plan.settings.first == OVNChassisBootstrap.Setting(key: "system-id", value: "gen-uuid"))
    }

    @Test("Unset and undetectable encap IP is flagged unresolved, not defaulted")
    func planUnresolvedEncapIP() {
        let plan = OVNChassisBootstrap.plan(
            config: OVNChassisConfig(),
            existing: freshHost,
            detectedEncapIP: nil,
            generatedSystemID: "gen-uuid")

        #expect(plan.encapIPUnresolved)
        #expect(!plan.settings.contains { $0.key == "ovn-encap-ip" })
        // The other keys are still planned; only the encap IP is blocked.
        #expect(plan.settings.contains { $0.key == "ovn-remote" })
    }

    @Test("Settings render as ovs-vsctl set arguments")
    func settingVsctlArgument() {
        let setting = OVNChassisBootstrap.Setting(key: "ovn-remote", value: "unix:/var/run/ovn/ovnsb_db.sock")
        #expect(setting.vsctlArgument == "external_ids:ovn-remote=unix:/var/run/ovn/ovnsb_db.sock")
    }
}
