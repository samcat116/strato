import Fluent
import Foundation

/// Whether a VM's disks can hold a full-VM checkpoint (STR-161).
///
/// A checkpoint is a libvirt system checkpoint: guest RAM and device state go
/// into an *internal* snapshot of the VM's own qcow2 disks, and libvirt refuses
/// the whole capture if any writable disk is in another format — a full-system
/// snapshot may not leave a writable disk out. Ceph RBD volumes are always
/// raw, so a VM with one attached has nowhere to keep its machine state; so
/// does a VM with a raw volume on a local pool.
///
/// Refused at admission with the reason, rather than accepted into a desired
/// state the agent would only report back as degraded. The agent checks the
/// live domain again (`DomainSnapshotXML.internalSnapshotBlockers`), because a
/// volume can be attached between this request and the capture.
/// `docs/internal/adr/0012-refuse-checkpoints-on-non-qcow2-disks.md` records why this is
/// a refusal for now rather than a second place to keep machine state.
enum VMCheckpointEligibility {

    /// The reason a checkpoint of the VM is refused, or nil when every
    /// writable volume attached to it is qcow2.
    ///
    /// Read-only volumes are left out on purpose: libvirt excludes a read-only
    /// disk from a snapshot by default, so it never blocks one.
    static func refusal(forVM vmID: UUID, on db: any Database) async throws -> String? {
        let blockers = try await Volume.query(on: db)
            .filter(\.$vm.$id == vmID)
            .filter(\.$readonly == false)
            .filter(\.$format != .qcow2)
            .with(\.$pool)
            .sort(\.$deviceName)
            .all()
        guard !blockers.isEmpty else { return nil }
        let named = blockers.map { volume -> String in
            let label = "'\(volume.name)'"
            if volume.pool?.mode == .ceph { return "\(label) (Ceph RBD)" }
            return "\(label) (\(volume.format.rawValue))"
        }
        let subject = blockers.count == 1 ? "volume" : "volumes"
        var reason =
            "VM cannot be checkpointed: a checkpoint is stored inside the VM's qcow2 disks, and writable "
            + "\(subject) \(named.joined(separator: ", ")) cannot hold one."
        if blockers.contains(where: { $0.pool?.mode == .ceph }) {
            reason += " Checkpoints are not supported yet for VMs with Ceph RBD volumes."
        }
        // Only a data volume can be detached; a boot volume is the VM.
        if blockers.allSatisfy({ $0.volumeType == .data }) {
            reason += " Detach the \(subject) to checkpoint this VM."
        }
        return reason
    }
}
