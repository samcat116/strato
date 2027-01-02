import Fluent
import Foundation
import StratoShared
import Vapor

extension DesiredStateAssembler {
    /// The live migrations this agent takes part in, as its side is to carry
    /// them out (STR-13, ADR 0015).
    ///
    /// The list is authoritative: an agent winds down a migration that is no
    /// longer on it. So every open migration is listed, even when its VM cannot
    /// be described.
    func desiredMigrations(
        _ migrations: [VMMigration], agentID: UUID, incoming: [UUID: DesiredVMState],
        imageGrants: inout Set<UUID>, on db: any Database
    ) async throws -> [DesiredVMMigration] {
        guard !migrations.isEmpty else { return [] }
        let peerIDs = Set(migrations.flatMap { [$0.sourceAgentID, $0.targetAgentID] })
        let peers = Dictionary(
            uniqueKeysWithValues: try await Agent.query(on: db).filter(\.$id ~~ Array(peerIDs)).all()
                .map { (try $0.requireID(), $0) })

        var entries: [DesiredVMMigration] = []
        for migration in migrations {
            let id = try migration.requireID()
            let vmID = migration.$vm.id
            if migration.localDisk != nil {
                let session = try await AgentProtocolSession.load(agentID: agentID, on: db)
                guard session.agreement.capabilities.contains(AgentProtocolCompatibility.localDiskMigration) else {
                    throw Abort(.conflict, reason: "Restore the local migration capable agent before continuing.")
                }
            }
            if migration.sourceAgentID == agentID, let directive = migration.sourceDirective {
                let target = peers[migration.targetAgentID]
                var outgoing = DesiredVMMigration.source(
                        migrationId: id, vmId: vmID, directive: directive,
                        // A verdict needs no peer. Before one, the target
                        // cannot be deregistered.
                        peerSPIFFEID: target?.identity.key ?? "", peerEndpoint: target?.liveMigrationEndpoint)
                if let disk = migration.localDisk {
                    outgoing.volumes.values = try await desiredVolumes(
                        ids: [disk.volumeID], attachedTo: { _ in true }, on: db, imageGrants: &imageGrants)
                    guard outgoing.volumes.values.count == 1,
                        case .local = outgoing.volumes.values.first?.storage.value
                    else { throw VMMoveRefusal.changedMeanwhile }
                }
                entries.append(outgoing)
            }
            if migration.targetAgentID == agentID, let directive = migration.targetDirective {
                let source = peers[migration.sourceAgentID]?.identity.key ?? ""
                guard let vm = incoming[vmID] else {
                    // Already reported on the VM.
                    entries.append(
                        .target(migrationId: id, vmId: vmID.uuidString, directive: directive, peerSPIFFEID: source))
                    continue
                }
                let volumeIDs = try await Volume.query(on: db).filter(\.$vm.$id == vmID).sort(\.$id).all()
                    .compactMap(\.id)
                entries.append(
                    .target(
                        migrationId: id, directive: directive, peerSPIFFEID: source, vm: vm,
                        volumes: try await desiredVolumes(
                            ids: volumeIDs, attachedTo: { _ in true }, on: db, imageGrants: &imageGrants)))
            }
        }
        return entries
    }
}
