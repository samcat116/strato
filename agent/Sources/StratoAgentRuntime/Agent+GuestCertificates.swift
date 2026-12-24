import Foundation
import Logging
import SPIFFEKit
import StratoAgentCore
import StratoAgentSPIFFE
import StratoShared

// MARK: - Guest certificates (STR-168)

extension Agent {
    func makeGuestCertificateManager() -> GuestCertificateManager {
        let downloader = makeMTLSArtifactDownloader()
        let base = controlPlaneHTTPBase
        return GuestCertificateManager(logger: logger) { guest, request in
            do {
                return try await downloader.issueGuestCertificate(
                    controlPlaneBaseURL: base, collection: guest.kind == .vm ? "vms" : "sandboxes",
                    guestID: guest.id, request: request)
            } catch let refusal as MTLSArtifactDownloader.GuestCertificateRefusal {
                throw GuestCertificateManager.Withdrawn(status: refusal.status) ?? refusal
            }
        }
    }

    /// Runs on every sync, so a guest that stopped, moved away or had its
    /// certificates turned off loses them here, and a restarted agent gets the
    /// others back.
    func reconcileGuestCertificates(_ message: DesiredStateMessage) async {
        await guestCertificates?.reconcile(Self.guestCertificates(in: message))
    }

    static func guestCertificates(
        in message: DesiredStateMessage
    ) -> [GuestWorkload: GuestCertificateManager.Assignment?] {
        var guests: [GuestWorkload: GuestCertificateManager.Assignment?] = [:]
        func add(_ kind: GuestWorkload.Kind, _ id: String, _ assigned: GuestCertificateAssignment?) {
            guard let id = UUID(uuidString: id) else { return }
            guests.updateValue(
                assigned.flatMap { assigned in
                    SPIFFEIdentity(uri: assigned.spiffeID).map {
                        .init(identity: $0, placementGeneration: assigned.placementGeneration)
                    }
                }, forKey: GuestWorkload(kind: kind, id: id))
        }
        for vm in message.vms.values where vm.desiredStatus != .absent {
            add(.vm, vm.vmID, vm.hasGuestCertificate ? vm.guestCertificate : nil)
        }
        for sandbox in message.sandboxes.values where sandbox.desiredStatus != .absent {
            add(.sandbox, sandbox.sandboxID, sandbox.hasGuestCertificate ? sandbox.guestCertificate : nil)
        }
        return guests
    }
}
