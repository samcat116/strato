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
        return GuestCertificateManager(meter: guestIdentityMeter, logger: logger) { guest, request in
            do {
                return try await downloader.issueGuestCertificate(
                    controlPlaneBaseURL: base, collection: guest.kind == .vm ? "vms" : "sandboxes",
                    guestID: guest.id, request: request)
            } catch let refusal as MTLSArtifactDownloader.GuestCertificateRefusal {
                throw GuestCertificateManager.Withdrawn(status: refusal.status)
                    ?? GuestCertificateManager.Unavailable(refusal.description)
            } catch let answer as MTLSArtifactDownloader.UnreadableGuestCertificate {
                throw GuestCertificateManager.Unreadable(answer.description)
            }
        }
    }

    /// Runs on every sync, so a guest that stopped, was deleted or had its
    /// certificates turned off loses them here, and a restarted agent gets the
    /// others back.
    func reconcileGuestCertificates(_ message: DesiredStateMessage) async {
        await guestCertificates?.reconcile(Self.guestCertificates(in: message))
    }

    static func guestCertificates(
        in message: DesiredStateMessage
    ) -> [GuestWorkload: GuestCertificateManager.Desired] {
        var guests: [GuestWorkload: GuestCertificateManager.Desired] = [:]
        func add(
            _ kind: GuestWorkload.Kind, _ id: String, _ generation: Int64,
            _ certificate: GuestCertificateManager.Desired.Certificate
        ) {
            guard let id = UUID(uuidString: id) else { return }
            guests[GuestWorkload(kind: kind, id: id)] = .init(generation: generation, certificate: certificate)
        }
        func certificate(
            _ assigned: GuestCertificateAssignment?, isAbsent: Bool
        ) -> GuestCertificateManager.Desired.Certificate {
            if isAbsent { return .guestRemoved }
            guard let assigned, let identity = SPIFFEIdentity(uri: assigned.spiffeID) else { return .off }
            return .assigned(.init(identity: identity, placementGeneration: assigned.placementGeneration))
        }

        for tombstone in message.tombstones.values {
            switch tombstone.kind {
            case .vm: add(.vm, tombstone.workloadID, tombstone.generation, .guestRemoved)
            case .sandbox: add(.sandbox, tombstone.workloadID, tombstone.generation, .guestRemoved)
            default: break
            }
        }
        for vm in message.vms.values {
            add(
                .vm, vm.vmID, vm.generation,
                certificate(vm.hasGuestCertificate ? vm.guestCertificate : nil, isAbsent: vm.desiredStatus == .absent))
        }
        for sandbox in message.sandboxes.values {
            add(
                .sandbox, sandbox.sandboxID, sandbox.generation,
                certificate(
                    sandbox.hasGuestCertificate ? sandbox.guestCertificate : nil,
                    isAbsent: sandbox.desiredStatus == .absent))
        }
        return guests
    }
}
