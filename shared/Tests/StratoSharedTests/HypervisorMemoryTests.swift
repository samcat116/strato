import Foundation
import Testing
@testable import StratoShared

@Suite("Hypervisor memory bounds")
struct HypervisorMemoryTests {
    @Test("Apple memory bounds are inclusive and require MiB alignment")
    func bounds() throws {
        let support = HypervisorSupport(
            type: .appleVirtualization, available: true, accelerated: true,
            minimumMemoryBytes: 512 << 20, maximumMemoryBytes: 2048 << 20)
        #expect(support.supportsMemorySize(512 << 20))
        #expect(support.supportsMemorySize(2048 << 20))
        for bytes in [Int64(0), Int64(511 << 20), Int64((512 << 20) + 1), Int64(2049 << 20)] {
            #expect(!support.supportsMemorySize(bytes))
        }
        #expect(try JSONDecoder().decode(HypervisorSupport.self, from: JSONEncoder().encode(support)) == support)
    }

    @Test("Every installed version survives a stored report, and an older report has none")
    func installedVersions() throws {
        for versions in [["1.19.0", "1.16.2"], nil] {
            let support = HypervisorSupport(
                type: .firecracker, available: true, accelerated: true, version: "1.19.0", installedVersions: versions)
            let stored = try JSONDecoder().decode(HypervisorSupport.self, from: JSONEncoder().encode(support))
            #expect(stored == support)
            #expect(stored._jsonInstalledVersions == versions)
        }
    }

    @Test("Older reports decode but cannot promise Apple memory support")
    func legacyReport() throws {
        let data = Data(#"{"type":"apple_virtualization","available":true,"accelerated":true}"#.utf8)
        let report = try JSONDecoder().decode(HypervisorSupport.self, from: data)
        #expect(report._jsonMinimumMemoryBytes == nil)
        #expect(!report.supportsMemorySize(512 << 20))
        #expect(HypervisorSupport(type: .qemu, available: true, accelerated: true).supportsMemorySize(1))
    }
}
