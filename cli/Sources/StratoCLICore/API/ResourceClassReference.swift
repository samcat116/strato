import Foundation
import StratoAPIClient

public func parseResourceClassReference(
    site: String?, classID: String?
) throws -> Components.Schemas.WorkloadResourceClassReference? {
    guard site != nil || classID != nil else { return nil }
    guard let site, let classID, UUID(uuidString: site) != nil, UUID(uuidString: classID) != nil else {
        throw CLIError.config("--resource-class-site and --resource-class-id must both be valid UUIDs")
    }
    return .init(siteID: site, classID: classID)
}

/// Which workloads a site can run as burstable right now, from the backends its online hosts enforce.
public func burstableAvailability(_ backends: [String]) -> String {
    let kinds = [("qemuVM", "QEMU VMs"), ("jailedFirecrackerSandbox", "sandboxes")]
        .filter { backends.contains($0.0) }.map(\.1)
    return kinds.isEmpty ? "nothing (no capable host online)" : kinds.joined(separator: ", ")
}

/// A workload's class and what it reserves on its host, such as "burstable (0.25 CPU, 2304 MiB)".
public func resourceClassSummary(
    kind: String?, reservation: Components.Schemas.WorkloadAdmittedReservation?, effectiveMemoryBytes: Int64?
) -> String {
    let kind = kind ?? "guaranteed"
    guard let reservation, let effectiveMemoryBytes else { return kind }
    let cpus = String(format: "%g", Double(reservation.cpuMicroUnits) / 1_000_000)
    return "\(kind) (\(cpus) CPU, \(effectiveMemoryBytes / 1_048_576) MiB)"
}
