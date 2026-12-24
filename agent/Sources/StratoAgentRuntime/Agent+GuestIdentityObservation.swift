import Foundation
import StratoAgentCore
import StratoAgentSPIFFE
import StratoShared

extension Agent {
    /// What this host knows of the identity daemon in a VM (STR-172). Nil for a
    /// VM without one, and where the agent serves no VM identities.
    ///
    /// Read when a report is built: unlike the guest agent's, the daemon's
    /// connection is held open, so its state is already here.
    func guestIdentityObservation(
        for vmID: UUID, spec: VMSpec, status: VMStatus
    ) async -> GuestIdentityObservation? {
        guard status == .running, spec.guestIdentityEnabled, let vmGuestIdentity else { return nil }
        return GuestIdentityObservation(await vmGuestIdentity.presence(vmID: vmID), checkedAt: Date())
    }
}

extension GuestIdentityObservation {
    init(_ presence: GuestIdentityPresence, checkedAt: Date) {
        switch presence {
        case .absent:
            self.init(daemon: .absent, checkedAt: checkedAt)
        case .connected(let version):
            self.init(daemon: .connected, daemonVersion: version, checkedAt: checkedAt)
        case .incompatible:
            self.init(daemon: .incompatible, checkedAt: checkedAt)
        }
    }
}
