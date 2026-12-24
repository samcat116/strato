import Foundation

/// The cgroups that hold one workload's limits.
///
/// The jailer puts everything in one cgroup. libvirt on a systemd host does
/// not: systemd owns the machine scope and carries the CPU weight there, where
/// the VM competes with its siblings, while libvirt sets the memory limits on
/// the `libvirt` cgroup it nests inside. That nested cgroup is also the threaded
/// domain that lists the QEMU process; the kernel refuses to list processes for
/// the `emulator` and `vcpu*` leaves below it.
public struct BurstableCgroupBoundary: Sendable, Equatable {
    /// Holds `cpu.weight`, and covers every process of the workload.
    public let rootPath: String
    /// Holds `memory.high` and `memory.max`, and lists the process.
    public let memoryPath: String

    /// A workload whose limits all live in one cgroup.
    public init(path: String) {
        self.rootPath = path
        self.memoryPath = path
    }

    private init(rootPath: String, memoryPath: String) {
        self.rootPath = rootPath
        self.memoryPath = memoryPath
    }

    /// The scope systemd-machined creates for a running libvirt QEMU domain.
    ///
    /// libvirt names the machine after the domain's runtime id, which changes at
    /// every start, so the id must come from libvirt for the current run. Nil for
    /// an inactive domain, and for a name libvirt would shorten or rewrite.
    public static func libvirtQEMU(
        domainID: Int32, name: String, cgroupRoot: String = "/sys/fs/cgroup"
    ) -> Self? {
        guard domainID > 0, UUID(uuidString: name) != nil else { return nil }
        let machine = "qemu-\(domainID)-\(name)".replacingOccurrences(of: "-", with: "\\x2d")
        let scope = "\(cgroupRoot)/machine.slice/machine-\(machine).scope"
        return Self(rootPath: scope, memoryPath: scope + "/libvirt")
    }
}
