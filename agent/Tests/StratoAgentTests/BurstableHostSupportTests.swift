import Foundation
import StratoShared
import Testing

@testable import StratoAgentCore

@Suite("burstable host support")
struct BurstableHostSupportTests {
    private static let host = [
        "/sys/fs/cgroup/cgroup.controllers": "cpuset cpu io memory pids\n",
        "/proc/1/cgroup": "0::/init.scope\n",
        "/proc/self/cgroup": "0::/system.slice/strato-agent.service\n",
    ]
    private static let machined: Set<String> = [
        "/run/systemd/system", "/usr/share/dbus-1/system-services/org.freedesktop.machine1.service",
    ]

    private func qemu(
        libvirt: Bool = true, files: [String: String] = Self.host, present: Set<String> = Self.machined
    ) -> BurstableHostSupport {
        .qemu(libvirtUsable: libvirt, readFile: { files[$0] }, fileExists: { present.contains($0) })
    }

    @Test("a systemd host with machined and libvirt supports burstable VMs, even while cpu is idle at the root")
    func qemuHost() {
        var files = Self.host
        files["/sys/fs/cgroup/cgroup.subtree_control"] = "memory pids\n"
        let support = qemu(files: files)
        #expect(support.enforcement.backend == .qemuVM)
        #expect(support.enforcement.supportsBurstable)
        #expect(support.unavailabilityReason == nil)
    }

    @Test("each missing host fact withholds burstable VMs and names the reason")
    func qemuRefusals() {
        var noCPU = Self.host
        noCPU["/sys/fs/cgroup/cgroup.controllers"] = "memory pids"
        // What a containerized agent sees with its own PID or cgroup namespace.
        var container = Self.host
        container["/proc/1/cgroup"] = "0::/"
        for (support, reason) in [
            (qemu(files: noCPU), "controllers"), (qemu(present: ["/run/systemd/system"]), "machined"),
            (qemu(present: []), "machined"), (qemu(libvirt: false), "libvirt is not usable"),
            (qemu(files: container), "hierarchy"), (qemu(files: [:]), "controllers"),
        ] {
            #expect(!support.enforcement.supportsBurstable)
            #expect(support.unavailabilityReason?.contains(reason) == true)
        }
    }

    @Test("sandboxes need the jailer and the unified hierarchy")
    func sandboxes() {
        func sandbox(
            jailed: Bool = true, blocked: String? = nil, files: [String: String] = Self.host
        ) -> BurstableHostSupport {
            .jailedSandbox(jailsNewSandboxes: jailed, jailerBlockedReason: blocked, readFile: { files[$0] })
        }
        #expect(sandbox().enforcement.backend == .jailedFirecrackerSandbox)
        #expect(sandbox().enforcement.supportsBurstable)
        #expect(sandbox(jailed: false).unavailabilityReason?.contains("without the jailer") == true)
        #expect(sandbox(blocked: "jailer missing").unavailabilityReason == "jailer missing")
        var hybrid = Self.host
        hybrid["/proc/self/cgroup"] = "5:memory:/user.slice\n0::/user.slice\n"
        for refused in [sandbox(jailed: false), sandbox(blocked: "jailer missing"), sandbox(files: hybrid)] {
            #expect(!refused.enforcement.supportsBurstable)
        }
    }

    @Test("a machine scope needs a running domain whose name is its id")
    func machineScope() throws {
        let id = UUID().uuidString
        let boundary = try #require(BurstableCgroupBoundary.libvirtQEMU(domainID: 1, name: id))
        #expect(boundary.memoryPath == boundary.rootPath + "/libvirt")
        for domainID in [Int32(-1), 0] {
            #expect(BurstableCgroupBoundary.libvirtQEMU(domainID: domainID, name: id) == nil)
        }
        #expect(BurstableCgroupBoundary.libvirtQEMU(domainID: 1, name: "../../other") == nil)
    }
}
