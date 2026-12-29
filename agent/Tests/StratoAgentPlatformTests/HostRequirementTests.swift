import Foundation
import StratoShared
import Testing

@testable import StratoAgentCore

@Suite("What an agent needs from its host")
struct HostRequirementTests {
    private static let everything = HostRequirementCheck.Setup(usesOVN: true, usesFRR: true, usesResolver: true)
    private static let nothing = HostRequirementCheck.Setup(usesOVN: false, usesFRR: false, usesResolver: false)

    private static func software(ovs minimum: SoftwareVersion?) -> HostSoftwareCatalog.Entry {
        HostSoftwareCatalog.Entry(
            "ovs", software: "Open vSwitch", platforms: ["linux", "macos"], installWhen: .ovn, provisioning: .apt,
            ownership: .sharedHost, binaries: ["ovs-vswitchd", "ovs-vsctl"], check: "", minimum: minimum)
    }

    private static let seedISO = HostSoftwareCatalog.Entry(
        "seed-iso", software: "Cloud-init seed ISO", platforms: ["linux", "macos"], installWhen: .base,
        provisioning: .apt, ownership: .sharedHost, binaries: ["genisoimage", "mkisofs"], anyBinarySuffices: true,
        check: "")

    private func problems(
        _ software: [HostSoftwareCatalog.Entry], setup: HostRequirementCheck.Setup = everything,
        installed: Set<String> = [], versions: [String: String] = [:]
    ) async -> [HostRequirementReport.Problem] {
        await HostRequirementCheck(
            software: software, setup: setup,
            isExecutable: { installed.contains(($0 as NSString).lastPathComponent) },
            version: { versions[$0] }
        ).run().problems
    }

    @Test("A host with an Open vSwitch below the minimum hears which version it has and which one is needed")
    func openVSwitchTooOld() async throws {
        let installed: Set<String> = ["ovs-vswitchd", "ovs-vsctl"]
        let problem = try #require(
            await problems([Self.software(ovs: "3.7")], installed: installed, versions: ["ovs": "3.5.1"]).first)
        #expect(problem.id == "ovs/version")
        #expect(problem.message.contains("3.5.1") && problem.message.contains("3.7"))
        #expect(
            await problems([Self.software(ovs: "3.7")], installed: installed, versions: ["ovs": "3.7.0"]).isEmpty)
    }

    @Test("A version that can't be read doesn't fail a host")
    func unreadableVersion() async {
        #expect(await problems([Self.software(ovs: "3.7")], installed: ["ovs-vswitchd", "ovs-vsctl"]).isEmpty)
    }

    @Test("Each missing program is named, but only where the host needs it")
    func missingPrograms() async {
        #expect(
            await problems([Self.software(ovs: nil)], installed: ["ovs-vsctl"])
                == [.init(id: "ovs/ovs-vswitchd", message: "ovs-vswitchd is not installed (Open vSwitch)")])
        #expect(await problems([Self.software(ovs: "3.7")], setup: Self.nothing).isEmpty)
    }

    @Test("One of two programs that do the same job is enough")
    func alternatives() async {
        #expect(await problems([Self.seedISO], installed: ["mkisofs"]).isEmpty)
        #expect(await problems([Self.seedISO]).map(\.id) == ["seed-iso/genisoimage", "seed-iso/mkisofs"])
    }

    @Test("The version of installed networking software counts only on a host that uses it")
    func unusedNetworking() async {
        #expect(
            await problems(
                [Self.software(ovs: "3.7")], setup: Self.nothing, installed: ["ovs-vswitchd", "ovs-vsctl"],
                versions: ["ovs": "3.5.1"]
            ).isEmpty)
        #if os(Linux)
        // Firecracker is optional, and used wherever it is installed.
        #expect(
            await problems(
                [HostSoftwareCatalog.firecracker], setup: Self.nothing, installed: ["firecracker", "jailer"],
                versions: ["firecracker": "1.0.0"]
            ).map(\.id) == ["firecracker/version"])
        #endif
    }

    @Test("The version of FRR counts only on a host that it connects")
    func unusedFRR() async {
        var frr: [String: String] { ["frr": "8.4"] }
        #if os(Linux)
        let installed: Set<String> = ["zebra", "vtysh"]
        #expect(await problems([HostSoftwareCatalog.frr], installed: installed, versions: frr).count == 1)
        #expect(
            await problems([HostSoftwareCatalog.frr], setup: Self.nothing, installed: installed, versions: frr).isEmpty)
        #endif
    }

    @Test("The setup follows the agent's config")
    func setupFromConfig() {
        var config = AgentConfig(controlPlaneURL: "wss://example.test/agent/ws", networkMode: .ovn)
        var setup = HostRequirementCheck.Setup(config: config, firecrackerBinaryPath: nil, frrConfig: nil)
        #expect(setup.usesOVN && setup.usesResolver && !setup.usesFRR)
        setup = .init(config: config, firecrackerBinaryPath: nil, frrConfig: "router bgp 65000\n")
        #expect(!setup.usesFRR, "FRR that somebody else configured is none of the agent's business")
        config = AgentConfig(controlPlaneURL: "wss://example.test/agent/ws", networkMode: .user)
        setup = .init(config: config, firecrackerBinaryPath: "/opt/firecracker", frrConfig: nil)
        #expect(!setup.usesOVN && !setup.usesResolver && !setup.usesFRR)
        #expect(setup.configuredPaths["firecracker"] == "/opt/firecracker")
    }

    @Test("Only what the next agent misses and this one doesn't counts")
    func comparison() {
        let known = HostRequirementReport.Problem(id: "libvirt/virsh", message: "virsh is not installed")
        let new = HostRequirementReport.Problem(id: "ovs/version", message: "too old")
        let next = HostRequirementReport(problems: [known, new])
        #expect(next.problems(notIn: HostRequirementReport(problems: [known])) == [new])
        // The wording may change between versions.
        let reworded = HostRequirementReport(problems: [.init(id: new.id, message: "3.5 is too old")])
        #expect(next.problems(notIn: reworded) == [known])
    }

    @Test("A report and a contract with fields from a later version can still be read")
    func laterFormats() throws {
        let report = try JSONDecoder().decode(
            HostRequirementReport.self,
            from: Data(#"{"schemaVersion":2,"problems":[{"id":"a","message":"b","fix":"c"}],"more":1}"#.utf8))
        #expect(report.problems == [.init(id: "a", message: "b")])
        #expect(
            try JSONDecoder().decode(AgentUpdateContract.self, from: Data(#"{"checksHost":true,"more":[]}"#.utf8))
                .checksHost)
        #expect(try JSONDecoder().decode(AgentUpdateContract.self, from: Data("{}".utf8)) == .none)
    }
}
