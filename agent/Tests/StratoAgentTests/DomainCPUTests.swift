import Foundation
import StratoShared
import Testing

@testable import StratoAgentCore
@testable import StratoAgentDomainXML

@Suite("VM CPU types")
struct DomainCPUTests {
    private static func node(
        _ type: VMCPUType, architecture: CPUArchitecture = .x86_64, accelerator: DomainAccelerator = .kvm,
        basis: CPUTypeBasis? = .amd
    ) throws -> DomainXMLNode {
        try DomainCPU.node(for: type, architecture: architecture, accelerator: accelerator, basis: basis)
    }

    /// The file is the released definition. If this fails, don't edit the file:
    /// VMs run on these lists, so an improvement needs a level of its own.
    @Test("the definition of a portable level never changes")
    func definitionsArePinned() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Goldens/PortableCPU.txt")
        var pinned: [String: String] = [:]
        for line in try String(contentsOf: url, encoding: .utf8).split(separator: "\n") {
            let key = line.split(separator: " ").prefix(2).joined(separator: " ")
            pinned[key] = String(line)
        }
        for basis in CPUTypeBasis.allCases {
            for level in VMCPUType.PortableLevel.allCases {
                let cpu = PortableCPU.definition(level, on: basis)
                let words =
                    ["\(basis)", level.rawValue, cpu.model] + cpu.required.sorted().map { "+" + $0 }
                    + cpu.disabled.sorted().map { "-" + $0 }
                #expect(words.joined(separator: " ") == pinned.removeValue(forKey: "\(basis) \(level.rawValue)"))
            }
        }
        #expect(pinned.isEmpty)
    }

    @Test("a level has all of the level below it, on every vendor", arguments: CPUTypeBasis.allCases)
    func levelsNest(_ basis: CPUTypeBasis) {
        let levels = VMCPUType.PortableLevel.allCases.map { Set(PortableCPU.definition($0, on: basis).required) }
        #expect(levels[0].isStrictSubset(of: levels[1]))
        #expect(levels[1].isStrictSubset(of: levels[2]))
    }

    /// From the x86-64 psABI, which names the levels.
    @Test("a level has the instructions its name promises", arguments: CPUTypeBasis.allCases)
    func levelsMatchTheABI(_ basis: CPUTypeBasis) {
        let v2: Set = ["cx16", "lahf_lm", "popcnt", "pni", "sse4.1", "sse4.2", "ssse3"]
        let v3: Set = ["avx", "avx2", "bmi1", "bmi2", "f16c", "fma", "abm", "movbe", "xsave"]
        let v4: Set = ["avx512f", "avx512bw", "avx512cd", "avx512dq", "avx512vl"]
        #expect(v2.isSubset(of: PortableCPU.definition(.v2, on: basis).required))
        #expect(v2.union(v3).isSubset(of: PortableCPU.definition(.v3, on: basis).required))
        #expect(v2.union(v3).union(v4).isSubset(of: PortableCPU.definition(.v4, on: basis).required))
    }

    @Test("the vendor decides what a level is built on, and an unknown one has none")
    func basis() {
        #expect(CPUTypeBasis(accelerator: .kvm, vendorID: "GenuineIntel") == .intel)
        #expect(CPUTypeBasis(accelerator: .kvm, vendorID: "AuthenticAMD") == .amd)
        #expect(CPUTypeBasis(accelerator: .kvm, vendorID: "HygonGenuine") == nil)
        #expect(CPUTypeBasis(accelerator: .kvm, vendorID: nil) == nil)
        #expect(CPUTypeBasis(accelerator: .tcg, vendorID: nil) == .emulated)
    }

    @Test("a host-CPU VM gets the element every VM had before CPU types")
    func hostElement() throws {
        #expect(
            try Self.node(.host).render().trimmingCharacters(in: .newlines)
                == "<cpu mode='host-passthrough' check='none'/>")
        #expect(try Self.node(.host, accelerator: .tcg).attribute("mode") == "maximum")
        #expect(try Self.node(.host, architecture: .arm64, basis: nil).attribute("mode") == "host-passthrough")
    }

    @Test("libvirt must refuse a model it can't provide rather than substitute one")
    func customElement() throws {
        for type in [VMCPUType.portable(.v3), .model("EPYC-Milan")] {
            let cpu = try Self.node(type)
            #expect(cpu.attribute("mode") == "custom")
            #expect(cpu.attribute("match") == "exact")
            #expect(cpu.attribute("check") == "partial")
            #expect(cpu.child(named: "model")?.attribute("fallback") == "forbid")
        }
        #expect(try Self.node(.model("EPYC-Milan")).children.count == 1)
    }

    @Test("a type this host can't build is refused by name")
    func refusals() throws {
        #expect(throws: DomainCPUError.unsupportedArchitecture(.portable(.v3), .arm64)) {
            try Self.node(.portable(.v3), architecture: .arm64)
        }
        #expect(throws: DomainCPUError.noPortableLevels(.portable(.v3))) {
            try Self.node(.portable(.v3), basis: nil)
        }
        var spec = DomainXMLBuilderTests.spec()
        spec.cpuType = "x86-64-v9"
        #expect(throws: DomainCPUError.unreadableType("x86-64-v9")) {
            try DomainXMLBuilder.build(DomainXMLBuilderTests.input(spec: spec))
        }
    }

    // MARK: - Changing a stopped VM

    private static func change(
        _ type: VMCPUType, _ xml: String, accelerator: DomainAccelerator = .kvm
    ) throws -> String? {
        try DomainRedefinition.applyingCPUType(
            type, toInactiveDomainXML: xml, architecture: .x86_64, accelerator: accelerator, basis: .amd)
    }

    @Test("changing the type replaces the CPU and nothing else, there and back")
    func changeAndBack() throws {
        let original = DomainRedefinitionTests.definedDomain()
        let portable = try #require(try Self.change(.portable(.v3), original))
        let parsed = try DomainXMLNode.parse(portable)
        let cpu = try #require(parsed.child(named: "cpu"))
        #expect(cpu.child(named: "model")?.text == "EPYC-IBPB")
        #expect(
            cpu.child(named: "numa") == (try DomainXMLNode.parse(original)).child(named: "cpu")?.child(named: "numa"))

        let named = try #require(try Self.change(.model("EPYC-Rome"), portable))
        #expect(!named.contains("<feature "))
        let back = try #require(try Self.change(.host, named))
        #expect(try DomainXMLNode.parse(back) == DomainXMLNode.parse(original))
    }

    @Test("a VM that has its CPU type already is not rewritten")
    func unchanged() throws {
        let host = DomainRedefinitionTests.definedDomain()
        #expect(try Self.change(.host, host) == nil)
        // libvirt writes this attribute into the definition by itself.
        #expect(
            try Self.change(
                .host, host.replacingOccurrences(of: "check='none'", with: "check='none' migratable='on'")) == nil)

        let portable = try #require(try Self.change(.portable(.v2), host))
        #expect(try Self.change(.portable(.v2), portable) == nil)
        let annotated = portable.replacingOccurrences(
            of: "<numa>", with: "<feature policy='require' name='vmx-ept'/><numa>")
        #expect(try Self.change(.portable(.v2), annotated) == nil)
        // The same model with other features is another CPU.
        #expect(try Self.change(.portable(.v3), portable) != nil)
    }
}
