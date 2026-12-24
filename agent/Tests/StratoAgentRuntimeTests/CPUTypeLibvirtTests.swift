#if os(Linux)
import Foundation
import Logging
import StratoAgentCore
import StratoShared
import Testing

@testable import StratoAgentDomainXML
@testable import StratoAgentRuntime

/// Starts a VM of every CPU type this host offers on a real libvirt, and reads
/// back the CPU QEMU gave it. A type is a promise that no feature is missing,
/// and only a started guest shows whether the promise holds.
///
/// Opt-in like `BurstableLibvirtTests`, and needs the same: root, a system
/// libvirtd and a kernel. The guest needs nothing else.
///
///     sudo STRATO_LIBVIRT_CPU_KERNEL=/boot/vmlinuz \
///       swift test --package-path agent --filter CPUTypeLibvirtTests
@Suite(
    "CPU types on a real libvirt", .serialized,
    .enabled(if: ProcessInfo.processInfo.environment["STRATO_LIBVIRT_CPU_KERNEL"] != nil))
struct CPUTypeLibvirtTests {
    private static let mebibyte: Int64 = 1 << 20

    // Short, because UNIX socket paths below it must fit in 107 bytes.
    private let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("strato-" + UUID().uuidString.prefix(8)).path
    private let id = UUID().uuidString
    private let service: LibvirtService

    init() {
        service = LibvirtService(
            logger: Logger(label: "cpu-types"), vmStoragePath: root,
            hardwareAccelerationEnabled: FileManager.default.fileExists(atPath: "/dev/kvm"))
    }

    private func spec(_ type: VMCPUType?) throws -> VMSpec {
        VMSpec(
            cpus: 1, maxCpus: 2, memoryBytes: 256 * Self.mebibyte, maxMemoryBytes: 512 * Self.mebibyte,
            boot: .directKernel(
                kernel: try #require(ProcessInfo.processInfo.environment["STRATO_LIBVIRT_CPU_KERNEL"]),
                initramfs: nil, cmdline: "console=ttyS0 panic=0"),
            volumes: [
                VolumeSpec(
                    volumeId: UUID(), deviceName: .disk(0), attachment: .file(path: root + "/disk.raw", format: .raw))
            ],
            cpuType: type)
    }

    private func virsh(_ arguments: String...) async throws -> String {
        let result = try await ProcessRunner.run(
            executableURL: URL(fileURLWithPath: "/usr/bin/virsh"), arguments: ["-c", "qemu:///system"] + arguments,
            timeout: .seconds(30), environment: nil)
        return String(decoding: result.standardOutput, as: UTF8.self)
    }

    /// The guest has no root disk to boot, so it wouldn't answer a clean shutdown.
    private func powerOff() async throws { _ = try await virsh("destroy", id) }

    private func cpu(inactive: Bool) async throws -> DomainXMLNode {
        let xml = inactive ? try await virsh("dumpxml", "--inactive", id) : try await virsh("dumpxml", id)
        return try #require(try DomainXMLNode.parse(xml).child(named: "cpu"))
    }

    private func withVM(_ type: VMCPUType?, _ body: () async throws -> Void) async throws {
        try FileManager.default.createDirectory(
            atPath: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        defer { try? FileManager.default.removeItem(atPath: root) }
        try Data(count: Int(Self.mebibyte)).write(to: URL(fileURLWithPath: root + "/disk.raw"))
        try await service.createVM(vmId: id, spec: try spec(type))
        do {
            try await body()
        } catch {
            try? await service.deleteVM(vmId: id)
            throw error
        }
        try await service.deleteVM(vmId: id)
    }

    @Test("a running guest has every feature its CPU type requires and none it disables")
    func guestsGetTheWholeType() async throws {
        let offered = try #require(await service.supportedCPUTypes())
        print("This host offers: \(offered.joined(separator: " "))")
        let levels = VMCPUType.PortableLevel.allCases.filter { offered.contains($0.rawValue) }
        #expect(!levels.isEmpty)
        let named = try #require(
            offered.last { VMCPUType.PortableLevel(rawValue: $0) == nil }.flatMap(VMCPUType.init(rawValue:)))

        for type in levels.map(VMCPUType.portable) + [named] {
            try await withVM(type) {
                let defined = try await cpu(inactive: true)
                try await service.bootVM(vmId: id)
                let live = try await cpu(inactive: false)
                #expect(live.child(named: "model")?.text == defined.child(named: "model")?.text)
                // libvirt rewrites the live element with what QEMU really gave the guest.
                var actual: [String: String] = [:]
                for feature in live.children where feature.name == "feature" {
                    actual[feature.attribute("name") ?? ""] = feature.attribute("policy")
                }
                for feature in defined.children where feature.name == "feature" {
                    let name = feature.attribute("name") ?? ""
                    #expect(
                        actual[name] == nil || actual[name] == feature.attribute("policy"),
                        "\(type.rawValue): \(name) is \(actual[name] ?? "")")
                }
                try await powerOff()
                // A start leaves nothing behind that would look like another CPU.
                try await service.convergeCPUType(vmId: id, spec: try spec(type))
                #expect(try await cpu(inactive: true) == defined)
            }
        }
    }

    @Test("a stopped VM changes its CPU type for the next start, and a running one does not")
    func typeChanges() async throws {
        let offered = try #require(await service.supportedCPUTypes())
        let type = try #require(offered.first.flatMap(VMCPUType.init(rawValue:)))
        try await withVM(nil) {
            let original = try await virsh("dumpxml", "--inactive", id)
            // From a control plane that knows no CPU types, and one that says `host`.
            try await service.convergeCPUType(vmId: id, spec: try spec(nil))
            try await service.convergeCPUType(vmId: id, spec: try spec(.host))
            #expect(try await virsh("dumpxml", "--inactive", id) == original)

            // A start may redefine other parts of the VM, so this looks at the CPU only.
            let originalCPU = try await cpu(inactive: true)
            try await service.bootVM(vmId: id)
            try await service.convergeCPUType(vmId: id, spec: try spec(type))
            #expect(try await cpu(inactive: true) == originalCPU)
            try await powerOff()

            try await service.convergeCPUType(vmId: id, spec: try spec(type))
            let changed = try await cpu(inactive: true)
            #expect(changed.attribute("mode") == "custom")
            #expect(changed.child(named: "numa") != nil, "memory hotplug needs the NUMA cell")
            try await service.bootVM(vmId: id)
            #expect(try await cpu(inactive: false).attribute("mode") == "custom")
            try await powerOff()

            try await service.convergeCPUType(vmId: id, spec: try spec(.host))
            try await service.bootVM(vmId: id)
            #expect(try await cpu(inactive: false).attribute("mode") != "custom")
        }
    }
}
#endif
