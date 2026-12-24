import Foundation
import StratoShared

/// Evidence validation for a process whose identity the backend has pinned.
/// The backend owns the path derivation; this verifier never writes or searches
/// descendants. Failure preserves an adopted process and blocks execution.
public enum BurstableCgroupEnforcement {
    public static var hostPageSizeBytes: Int64 { Int64(NSPageSize()) }

    /// The kernel must offer both controllers at the root. What the root passes
    /// on to its children (`cgroup.subtree_control`) is not a precondition:
    /// systemd withdraws `cpu` there while nothing on the host uses it and
    /// enables it again for the first scope with a weight, and the jailer enables
    /// what it needs itself. The readback before a guest runs is what proves the
    /// controllers reached the workload. This code never enables controllers.
    public static func requireDelegatedControllers(
        parentPath: String = "/sys/fs/cgroup",
        readFile: (String) -> String? = { try? String(contentsOfFile: $0, encoding: .utf8) }
    ) throws {
        let controllers = Set(
            (readFile(parentPath + "/cgroup.controllers") ?? "").split(whereSeparator: { $0.isWhitespace }))
        guard controllers.contains("cpu"), controllers.contains("memory") else {
            throw ConvergenceError.blocked(
                "Burstable execution requires delegated cgroup-v2 CPU and memory controllers")
        }
    }

    public static func verify(
        processID: Int32, boundary: BurstableCgroupBoundary, expected: BurstableCgroupBoundary,
        limits: BurstableResourceLimits, pageSize: Int64,
        cgroupRoot: String = "/sys/fs/cgroup", procRoot: String = "/proc",
        allowedMembershipSuffixes: [String] = [], alternativeLimits: BurstableResourceLimits? = nil,
        readFile: (String) -> String? = { try? String(contentsOfFile: $0, encoding: .utf8) }
    ) throws {
        try verifyOwnership(
            processID: processID, boundary: boundary, expected: expected,
            cgroupRoot: cgroupRoot, procRoot: procRoot,
            allowedMembershipSuffixes: allowedMembershipSuffixes, readFile: readFile)
        guard
            let readback = BurstableCgroupReadback.sample(
                boundary: boundary, cgroupRoot: cgroupRoot, readFile: readFile)
        else { throw ConvergenceError.blocked("The owned cgroup boundary disappeared") }
        let matches =
            try alternativeLimits.map { try readback.matchesTransition(from: limits, to: $0, pageSize: pageSize) }
            ?? readback.matches(limits, pageSize: pageSize)
        guard matches else {
            throw ConvergenceError.blocked(
                "Effective burstable memory/CPU controls do not match the admitted aligned targets")
        }
    }
    public static func verifyOwnership(
        processID: Int32, boundary: BurstableCgroupBoundary, expected: BurstableCgroupBoundary,
        cgroupRoot: String = "/sys/fs/cgroup", procRoot: String = "/proc",
        allowedMembershipSuffixes: [String] = [],
        readFile: (String) -> String? = { try? String(contentsOfFile: $0, encoding: .utf8) }
    ) throws {
        guard processID > 0, boundary == expected,
            BurstableCgroupReadback.sample(
                boundary: boundary, cgroupRoot: cgroupRoot, readFile: readFile) != nil
        else { throw ConvergenceError.blocked("Burstable workload has no exact owned cgroup boundary") }
        let expectedMembership = String(boundary.memoryPath.dropFirst(cgroupRoot.count))
        let acceptedMemberships = [expectedMembership] + allowedMembershipSuffixes.map { expectedMembership + $0 }
        guard let membership = readFile("\(procRoot)/\(processID)/cgroup"),
            membership.split(separator: "\n").filter({ $0.hasPrefix("0::") }).count == 1,
            let unified = membership.split(separator: "\n").first(where: { $0.hasPrefix("0::") }),
            acceptedMemberships.contains(String(unified.dropFirst(3))),
            // An accepted leaf is a threaded cgroup, where the kernel refuses to
            // read cgroup.procs. Its processes are listed by the domain above it,
            // which is the cgroup that carries the memory limits.
            let members = readFile(boundary.memoryPath + "/cgroup.procs"),
            members.split(whereSeparator: { $0.isWhitespace }).contains(Substring(String(processID)))
        else { throw ConvergenceError.blocked("Burstable process is outside its exact owned cgroup boundary") }
    }

}
