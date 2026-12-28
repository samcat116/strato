import Foundation
import StratoShared

/// Errors that can occur when interacting with a hypervisor service.
///
/// Lives in Core so reconciliation policy can classify driver failures without
/// importing the runtime driver implementations. The decisions taken from these cases — `OrphanDeleteAdoption` below, which
/// governs whether a delete may unlink a VM's disk — are worth pinning.
public enum HypervisorServiceError: Error, LocalizedError, Sendable {
    /// The specified VM was not found
    case vmNotFound(String)

    /// Invalid configuration provided
    case invalidConfiguration(String)

    /// Disk operation failed
    case diskError(String)

    /// The hypervisor binary is not installed
    case hypervisorNotInstalled(String)

    /// Timeout waiting for operation
    case timeout(String)

    /// Operation not supported by this hypervisor
    case notSupported(String)

    /// An orphaned VM's hypervisor process no longer exists, so there is
    /// nothing to re-adopt. The VM's on-host state (disks) may still exist;
    /// re-creating it is the way to recover.
    case adoptionTargetGone(String)

    public var errorDescription: String? {
        switch self {
        case .vmNotFound(let vmId):
            return "VM not found: \(vmId)"
        case .invalidConfiguration(let message):
            return "Invalid configuration: \(message)"
        case .diskError(let message):
            return "Disk error: \(message)"
        case .hypervisorNotInstalled(let path):
            return "Hypervisor not installed at: \(path)"
        case .timeout(let operation):
            return "Timeout during: \(operation)"
        case .notSupported(let operation):
            return "Operation not supported: \(operation)"
        case .adoptionTargetGone(let message):
            return "Orphaned VM's process is gone: \(message)"
        }
    }
}

/// What re-adopting an orphan told a delete about the VM's hypervisor process
/// — which is what decides whether the delete may take the VM's files with it
/// (STR-179).
public enum OrphanDeleteAdoption: Equatable, Sendable {
    /// The session is back, so the delete runs the normal driver path and the
    /// driver reclaims everything itself.
    case adopted

    /// The host has no process for this VM, so there is nothing to tear down —
    /// and, the reason this case exists separately, nothing running from the
    /// VM's disks either.
    ///
    /// A driver raises `adoptionTargetGone` only on that evidence: libvirtd says
    /// it has no such domain, or the process table shows no Firecracker with the
    /// VM's id. A control socket that is missing or does not answer is not
    /// enough, because `Agent.adoptVM` answers the same error by re-creating the
    /// VM over the very same disks.
    case processGone

    /// Adoption failed without settling the question: no driver for the VM's
    /// backend on this host, a re-adoption handshake that timed out, a backend
    /// that cannot re-adopt at all. The VM may still be running, so its files
    /// stay put under the manual-cleanup contract.
    case indeterminate

    /// Classifies a failed re-adoption. Anything that is not positive evidence
    /// of a gone process is `.indeterminate` — the default has to be the answer
    /// that leaves a possibly-live guest's disk alone.
    public static func classify(adoptionFailure error: any Error) -> OrphanDeleteAdoption {
        guard let error = error as? HypervisorServiceError else { return .indeterminate }
        if case .adoptionTargetGone = error { return .processGone }
        return .indeterminate
    }
}
