import Fluent
import StratoShared
import Vapor

extension AgentMaintenanceLoop {
    /// Recover both missed dispatch and the absence of a fresh Ceph client
    /// at create time. Never move an existing reconciler or a VM's boot disk.
    func sweepUnplacedCephVolumes() async {
        guard !isShutDown, !app.didShutdown,
            await app.coordination.acquireSweepLock("unplaced_ceph_volumes")
        else { return }
        do {
            let db = app.db
            let cutoff = try await ClusterClock.read(on: db)
            let waiting = try await Volume.query(on: db)
                .filter(\.$reconcilerAgentId == nil)
                .filter(\.$desiredStatus == .present)
                .filter(\.$volumeType == .data)
                .filter(\.$vm.$id == nil)
                .filter(\.$observedGeneration == 0)
                .filter(\.$convergenceDeadline > cutoff.date)
                .join(StoragePool.self, on: \Volume.$pool.$id == \StoragePool.$id)
                .filter(StoragePool.self, \.$mode == .ceph)
                .all()
            guard !waiting.isEmpty else { return }
            let agents = try await Agent.query(on: db).all()
            let exportCapable =
                waiting.contains { $0.sourceSnapshotID != nil }
                ? try await VolumeService.agents(offering: AgentProtocolCompatibility.volumeSnapshotExport, on: db)
                : []
            let instant = try await ClusterClock.read(on: db)
            for volume in waiting {
                try checkTickPreconditions()
                guard volume.failedGeneration != volume.generation, let id = volume.id else { continue }
                let pool = try volume.joined(StoragePool.self)
                let eligible =
                    volume.sourceSnapshotID == nil
                    ? agents : agents.filter { $0.id.map(exportCapable.contains) ?? false }
                do {
                    let agents = try await eligible.serving(projectID: volume.$project.id, on: db)
                    try await VolumeService.placeCephVolume(
                        volumeID: id, generation: volume.generation, sourceImageID: volume.$sourceImage.id,
                        requiresIOLimits: volume.ioLimits != nil, pool: pool, agents: agents,
                        at: instant, on: db, app: app)
                } catch {
                    app.logger.error("Ceph placement failed for volume \(id): \(error)")
                }
            }
        } catch {
            app.logger.error("Could not recover unplaced Ceph volumes: \(error)")
        }
    }
}
