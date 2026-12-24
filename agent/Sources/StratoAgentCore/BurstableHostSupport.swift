import Foundation
import StratoShared

/// What this host can prove about burstable limits, per backend.
///
/// The control plane places burstable workloads only where all four facts hold,
/// and the agent refuses them everywhere else. The facts describe the host;
/// every workload's own limits are still read back before its guest runs.
public struct BurstableHostSupport: Sendable, Equatable {
    public let enforcement: WorkloadResourceClassEnforcement
    /// Why burstable is unavailable, for the log. Nil when it is available.
    public let unavailabilityReason: String?

    /// QEMU under libvirt. The limits land in a scope that systemd-machined
    /// creates, so the host has to run systemd with machined, and this process
    /// has to see the host's cgroup hierarchy rather than a container's.
    public static func qemu(
        libvirtUsable: Bool,
        cgroupRoot: String = "/sys/fs/cgroup", procRoot: String = "/proc",
        readFile: (String) -> String? = Self.read,
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> Self {
        let machined =
            fileExists("/run/systemd/system")
            && machinedServicePaths.contains(where: fileExists)
        // PID 1 sits in init.scope only when seen from the host's own process and
        // cgroup namespaces. Inside a container the paths would not match.
        let hostHierarchy = readFile("\(procRoot)/1/cgroup").map { unifiedPath($0) == "/init.scope" } ?? false
        return Self(
            backend: .qemuVM,
            checks: Checks(
                controllers: controllers(cgroupRoot: cgroupRoot, readFile: readFile),
                ownership: machined ? nil : "systemd-machined is not installed, so libvirt creates no machine scope",
                preExecution: libvirtUsable ? nil : "libvirt is not usable",
                readback: hostHierarchy ? nil : "the agent does not see the host's cgroup hierarchy"))
    }

    /// Sandboxes under Firecracker's jailer, which creates the cgroup and sets
    /// its limits before it starts Firecracker. Unjailed sandboxes have none.
    public static func jailedSandbox(
        jailsNewSandboxes: Bool, jailerBlockedReason: String?,
        cgroupRoot: String = "/sys/fs/cgroup", procRoot: String = "/proc",
        readFile: (String) -> String? = Self.read
    ) -> Self {
        let unified = readFile("\(procRoot)/self/cgroup").map { unifiedPath($0) != nil } ?? false
        let jailer = jailsNewSandboxes ? jailerBlockedReason : "sandboxes on this host run without the jailer"
        return Self(
            backend: .jailedFirecrackerSandbox,
            checks: Checks(
                controllers: controllers(cgroupRoot: cgroupRoot, readFile: readFile),
                ownership: jailer, preExecution: jailer,
                readback: unified ? nil : "the host does not use the unified cgroup v2 hierarchy"))
    }

    /// The reason each fact does not hold, or nil where it does.
    private struct Checks {
        let controllers: String?
        let ownership: String?
        let preExecution: String?
        let readback: String?
    }

    private init(backend: WorkloadResourceClassBackend, checks: Checks) {
        enforcement = WorkloadResourceClassEnforcement(
            backend: backend, controllersDelegated: checks.controllers == nil,
            stableOwnership: checks.ownership == nil, preExecutionEnforcement: checks.preExecution == nil,
            effectiveReadback: checks.readback == nil)
        var reasons: [String] = []
        for reason in [checks.controllers, checks.ownership, checks.preExecution, checks.readback].compactMap({ $0 })
        where !reasons.contains(reason) {
            reasons.append(reason)
        }
        unavailabilityReason = reasons.isEmpty ? nil : reasons.joined(separator: "; ")
    }

    private static let machinedServicePaths = [
        "/usr/share/dbus-1/system-services/org.freedesktop.machine1.service",
        "/usr/local/share/dbus-1/system-services/org.freedesktop.machine1.service",
    ]

    public static func read(_ path: String) -> String? { try? String(contentsOfFile: path, encoding: .utf8) }

    private static func controllers(cgroupRoot: String, readFile: (String) -> String?) -> String? {
        do {
            try BurstableCgroupEnforcement.requireDelegatedControllers(parentPath: cgroupRoot, readFile: readFile)
            return nil
        } catch {
            return "the cgroup v2 cpu and memory controllers are not both available"
        }
    }

    /// The path on a unified-only hierarchy; nil when v1 controllers are mounted.
    private static func unifiedPath(_ membership: String) -> String? {
        let lines = membership.split(separator: "\n")
        guard lines.count == 1, let line = lines.first, line.hasPrefix("0::") else { return nil }
        return String(line.dropFirst(3))
    }
}
