import Testing

@testable import StratoAgentCore

@Suite("TAP Interface Naming")
struct TapInterfaceNameTests {

    @Test("TAP name never exceeds the Linux IFNAMSIZ limit (15 chars)")
    func tapNameFitsInterfaceNameLimit() {
        let vmIds = [
            "550e8400-e29b-41d4-a716-446655440000",  // a typical UUID (36 chars)
            "00000000-0000-0000-0000-000000000000",
            "short",
            "",
            String(repeating: "a", count: 256),  // pathologically long
        ]
        for vmId in vmIds {
            let name = tapInterfaceName(for: vmId, nicIndex: 0)
            #expect(name.count <= 15, "'\(name)' exceeds IFNAMSIZ for vmId '\(vmId)'")
            #expect(name.hasPrefix("tap"))
        }
    }

    @Test("NIC 0 keeps the historical vmId-only name; higher indices differ but stay within limits")
    func perNICNames() {
        let vmId = "550e8400-e29b-41d4-a716-446655440000"
        // A fixed expectation guards against an accidental change to the digest,
        // which would strand devices created by an earlier agent build.
        #expect(tapInterfaceName(for: vmId, nicIndex: 0) == "tap0000e83a5048")

        var seen: Set<String> = []
        for index in 0..<8 {
            let name = tapInterfaceName(for: vmId, nicIndex: index)
            #expect(name.count <= 15)
            #expect(name.hasPrefix("tap"))
            #expect(!seen.contains(name), "NIC \(index) collided with an earlier NIC's name")
            seen.insert(name)
        }
    }

    @Test("Distinct vmIds produce distinct TAP names")
    func tapNamesAreDistinct() {
        let vmIds = (0..<1000).map { "vm-\($0)" }
        let names = Set(vmIds.map { tapInterfaceName(for: $0, nicIndex: 0) })
        #expect(names.count == vmIds.count)
    }

    // MARK: - Sandbox NIC devices (issue STR-100)

    @Test("A sandbox NIC's three devices are distinct and each exactly 15 chars")
    func sandboxDeviceNamesFitAndDiffer() {
        let sandboxIds = [
            "0d9f8c6a-3f21-4b0e-9a44-8a1c2f9b7e10",
            "short",
            "",
            String(repeating: "z", count: 256),
        ]
        for sandboxId in sandboxIds {
            for nicIndex in 0..<4 {
                let names = sandboxNICDeviceNames(sandboxId: sandboxId, nicIndex: nicIndex)
                let all = [names.tap, names.vethHost, names.vethPeer]
                for name in all {
                    #expect(name.count == 15, "'\(name)' is not exactly IFNAMSIZ-1 characters")
                }
                #expect(Set(all).count == 3)
                #expect(names.tap.hasPrefix("tap"))
                #expect(names.vethHost.hasPrefix("vth"))
                #expect(names.vethPeer.hasPrefix("vtp"))
            }
        }
    }

    @Test("A sandbox's TAP has the name the VM helper derives, so one digest serves both")
    func sandboxTAPSharesTheVMDigest() {
        let sandboxId = "0d9f8c6a-3f21-4b0e-9a44-8a1c2f9b7e10"
        for nicIndex in 0..<4 {
            let names = sandboxNICDeviceNames(sandboxId: sandboxId, nicIndex: nicIndex)
            #expect(names.tap == tapInterfaceName(for: sandboxId, nicIndex: nicIndex))
        }
    }

    @Test("Sandbox devices do not collide across sandboxes or roles")
    func sandboxDeviceNamesAreGloballyDistinct() {
        var seen: Set<String> = []
        for index in 0..<500 {
            let names = sandboxNICDeviceNames(sandboxId: "sandbox-\(index)", nicIndex: 0)
            for name in [names.tap, names.vethHost, names.vethPeer] {
                #expect(!seen.contains(name), "'\(name)' collided")
                seen.insert(name)
            }
        }
    }
}
