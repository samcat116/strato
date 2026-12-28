import Foundation
import Testing

@testable import StratoCLICore

@Suite("VM network selectors")
struct VMNetworkInputTests {
    @Test("VM creation requires exactly one network selector")
    func singleNetwork() throws {
        let id = UUID().uuidString
        let group = UUID().uuidString
        let selected = try VMNetworkInput(id: id, name: nil, securityGroups: [group], file: nil)
        #expect(selected.single?.networkId == id)
        #expect(selected.single?.securityGroupIds == [group])
        #expect(selected.interfaces == nil)
        let named = try VMNetworkInput(id: nil, name: "private", securityGroups: [], file: nil)
        #expect(named.single?.networkName == "private")
        #expect(named.single?.securityGroupIds == nil)

        for (network, name) in [(nil, nil), (id, "net"), ("invalid", nil), (nil, "  ")] as [(String?, String?)] {
            #expect(throws: CLIError.self) {
                try VMNetworkInput(id: network, name: name, securityGroups: [], file: nil)
            }
        }
    }

    @Test("JSON preserves the order, groups and MTU of NICs and cannot mix with scalar flags")
    func severalNetworks() throws {
        try withTemporaryDirectory { directory in
            let file = directory.appendingPathComponent("interfaces.json")
            let id = UUID().uuidString
            let input = """
                [{"networkName":"first","mtu":1500},{"networkId":"\(id)","securityGroupIds":["\(id)"]}]
                """
            try Data(input.utf8).write(to: file)
            let networks = try VMNetworkInput(id: nil, name: nil, securityGroups: [], file: file.path)
            #expect(networks.single == nil)
            #expect(
                networks.interfaces == [
                    .init(networkName: "first", mtu: 1500), .init(networkId: id, securityGroupIds: [id]),
                ])
            #expect(throws: CLIError.self) {
                try VMNetworkInput(id: id, name: nil, securityGroups: [], file: file.path)
            }
            #expect(throws: CLIError.self) {
                try VMNetworkInput(id: nil, name: nil, securityGroups: [id], file: file.path)
            }
        }
    }

    @Test(
        "Rejects invalid NIC definitions",
        arguments: [
            "[]", "invalid", "[{}]", #"[{"networkName":"x","networkId":"y"}]"#,
            #"[{"networkName":"x"},{"mtu":1400}]"#, #"[{"networkName":"x","mtu":1}]"#,
            #"[{"networkName":"x","securityGroupIds":["invalid"]}]"#,
            #"[{"networkName":"x"},{"networkName":"y","securityGroupIDs":[]}]"#,
        ])
    func invalid(_ json: String) throws {
        try withTemporaryDirectory { directory in
            let file = directory.appendingPathComponent("interfaces.json")
            try Data(json.utf8).write(to: file)
            #expect(throws: CLIError.self) {
                try VMNetworkInput(id: nil, name: nil, securityGroups: [], file: file.path)
            }
        }
    }

    @Test("Rejects oversized NIC documents even when a valid array fits at the beginning")
    func oversized() throws {
        try withTemporaryDirectory { directory in
            let file = directory.appendingPathComponent("interfaces.json")
            let input = #"[{"networkName":"private"}]"# + String(repeating: " ", count: 64 * 1024)
            try Data(input.utf8).write(to: file)
            #expect(throws: CLIError.self) {
                try VMNetworkInput(id: nil, name: nil, securityGroups: [], file: file.path)
            }
        }
    }
}
