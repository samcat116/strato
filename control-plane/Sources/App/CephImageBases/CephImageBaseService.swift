import Fluent
import Foundation
import SQLKit
import StratoShared
import Vapor

/// Creates, places and removes the image bases of Ceph pools (STR-160).
///
/// A base only makes volume creation faster. Whenever one can't be had, the
/// volume's own agent imports the image, as every agent did before.
struct CephImageBaseService: Sendable {
    /// How long a pool that is being left waits for its images to be removed.
    static let removalTimeLimit: TimeInterval = 120

    let app: Application

    /// Makes sure that the pool gets a base for a new volume's image. Call it
    /// before an agent can see the volume, or that agent imports the image.
    ///
    /// Returns the agent that has a new base to import. Wake it only after
    /// giving back a pinned `db`: ringing a doorbell takes another connection.
    func prepare(
        imageID: UUID?, kind: ArtifactKind, pool: StoragePool, on db: any Database
    ) async -> String? {
        guard pool.mode == .ceph, let imageID else { return nil }
        do {
            guard let image = try await Image.query(on: db).filter(\.$id == imageID).with(\.$artifacts).first()
            else { return nil }
            return try await ensure(image: image, kind: kind, pool: pool, on: db)
        } catch {
            app.logger.warning(
                "Could not prepare an image's base in a Ceph pool; the volume imports the image itself",
                metadata: ["imageId": .string(imageID.uuidString), "error": .string("\(error)")])
            return nil
        }
    }

    private func ensure(
        image: Image, kind: ArtifactKind, pool: StoragePool, on db: any Database
    ) async throws -> String? {
        guard let artifactID = Self.artifact(of: image, kind: kind)?.id else { return nil }
        let poolID = try pool.requireID()
        guard let importer = try await capableAgents(for: pool, on: db).first else { return nil }
        // A failed base gets another try with each new volume.
        let changed = try await sql(db).raw(
            """
            INSERT INTO ceph_image_bases
                (id, storage_pool_id, image_artifact_id, desired_status, generation, ready, agent_id)
            VALUES
                (\(bind: UUID()), \(bind: poolID), \(bind: artifactID), 'Present', 1, false, \(bind: importer))
            ON CONFLICT (storage_pool_id, image_artifact_id) DO UPDATE
                SET generation = ceph_image_bases.generation + 1, last_error = NULL, agent_id = \(bind: importer)
                WHERE ceph_image_bases.last_error IS NOT NULL AND ceph_image_bases.desired_status = 'Present'
            RETURNING agent_id
            """
        ).first()
        return changed == nil ? nil : importer
    }

    /// The artifact that a volume of this kind is made from.
    static func artifact(of image: Image, kind: ArtifactKind) -> ImageArtifact? {
        (image.$artifacts.value ?? []).first { $0.kind == kind && $0.isUsable }
    }

    // MARK: - Reports

    /// Applies what the agent says about the bases that it imports or removes.
    /// Returns the agents to wake, because their volumes may wait for one.
    func apply(_ report: ObservedStateReport, on db: any Database) async throws -> Set<String> {
        guard report.hasVolumes else { return [] }
        let bases = try await CephImageBase.query(on: db).filter(\.$agentId == report.agentID).all()
        guard !bases.isEmpty else { return [] }
        var settledPools: Set<UUID> = []
        let reported = Dictionary(
            try report.volumes.values.map { (try UUID(protocolString: $0.volumeID), $0) },
            uniquingKeysWith: { first, _ in first })
        let confirmed = try ObservedInventoryGuard.ConfirmedAbsences(report)
        for base in bases {
            let id = try base.requireID()
            let observed = reported[id]
            // An agent that has not read the request yet doesn't list the base
            // either, so only its explicit confirmation removes the row.
            if base.desiredStatus == .absent, observed == nil,
                confirmed.covers(id: id, kind: .volume, generation: base.generation)
            {
                try await sql(db).raw(
                    "DELETE FROM ceph_image_bases WHERE id = \(bind: id) AND generation = \(bind: base.generation)"
                ).run()
                continue
            }
            let failed = observed?.hasLastError == true && observed?.failedGeneration == base.generation
            let error = failed ? observed?.lastError : nil
            let ready =
                observed.map {
                    $0.present && !$0.hasConvergencePhase && !$0.hasLastError
                        && $0.observedGeneration >= base.generation
                } ?? false
            guard ready != base.ready || error != base.lastError else { continue }
            let updated = try await sql(db).raw(
                """
                UPDATE ceph_image_bases SET ready = \(bind: ready), last_error = \(bind: error)
                WHERE id = \(bind: id) AND generation = \(bind: base.generation) AND agent_id = \(bind: report.agentID)
                RETURNING id
                """
            ).first()
            guard updated != nil else { continue }
            if let error {
                app.logger.warning(
                    "An image's base in a Ceph pool failed; volumes there import the image themselves",
                    metadata: [
                        "imageBaseId": .string(id.uuidString), "strato.agent.id": .string(report.agentID),
                        "error": .string(error),
                    ])
            }
            if ready || error != nil { settledPools.insert(base.$pool.id) }
        }
        return try await agentsWaiting(in: settledPools, on: db)
    }

    // MARK: - Maintenance

    /// Removes the bases of deleted artifacts, and moves unfinished work off
    /// agents that can't do it. Every replica may run this.
    func sweep() async {
        do {
            try await removeOrphans()
            try await reassign()
        } catch {
            app.logger.error("Ceph image base sweep failed: \(error)")
        }
    }

    /// Lets a deleted image's space go without waiting for the sweep.
    func removeOrphansNow() async {
        do { try await removeOrphans() } catch {
            app.logger.warning("Could not remove a deleted image from Ceph pools; the sweep tries again: \(error)")
        }
    }

    /// Asks for the removal of bases whose artifact is gone. An image can go in
    /// several ways, so this follows the foreign key and not the requests.
    func removeOrphans() async throws {
        try await requestRemoval(where: "image_artifact_id IS NULL")
    }

    private func requestRemoval(where condition: SQLQueryString) async throws {
        struct Row: Decodable { let agent_id: String? }
        let rows = try await sql(app.db).raw(
            """
            UPDATE ceph_image_bases
            SET desired_status = 'Absent', image_artifact_id = NULL, generation = generation + 1,
                ready = false, last_error = NULL, removal_requested_at = now()
            WHERE desired_status = 'Present' AND \(condition)
            RETURNING agent_id
            """
        ).all(decoding: Row.self)
        await nudge(Set(rows.compactMap(\.agent_id)))
    }

    private func reassign() async throws {
        let unfinished = try await CephImageBase.query(on: app.db)
            .filter(\.$ready == false).with(\.$pool).all()
        var capable: [UUID: [String]] = [:]
        for base in unfinished {
            let agents: [String]
            if let known = capable[base.$pool.id] {
                agents = known
            } else {
                agents = try await capableAgents(for: base.pool, on: app.db)
                capable[base.$pool.id] = agents
            }
            if let current = base.agentId, agents.contains(current) { continue }
            // With no other agent, a removal waits for its agent to come back.
            // An import must not: volumes wait for it.
            if agents.isEmpty, base.agentId == nil || base.desiredStatus == .absent { continue }
            let replacement = agents.first
            let id = try base.requireID()
            let moved = try await sql(app.db).raw(
                """
                UPDATE ceph_image_bases SET agent_id = \(bind: replacement), last_error = NULL
                WHERE id = \(bind: id) AND generation = \(bind: base.generation)
                    AND agent_id IS NOT DISTINCT FROM \(bind: base.agentId)
                RETURNING id
                """
            ).first()
            guard moved != nil else { continue }
            await nudge(Set([base.agentId, replacement].compactMap { $0 }))
            if replacement == nil { await nudge(try await agentsWaiting(in: [base.$pool.id], on: app.db)) }
        }
    }

    // MARK: - Leaving a pool

    /// Empties the pool of bases before its credentials or coordinates go.
    ///
    /// Throws while an agent is still removing them. When none can, for example
    /// because the operator has already revoked the key, the images stay behind
    /// in the namespace: nothing here could ever remove them. An agent whose key
    /// was revoked can't even list its volumes, so it reports neither success nor
    /// failure. That is why it gets a limited time.
    func requireNoBases(in pool: StoragePool) async throws {
        let poolID = try pool.requireID()
        try await requestRemoval(where: "storage_pool_id = \(bind: poolID)")
        let bases = try await CephImageBase.query(on: app.db).filter(\.$pool.$id == poolID).all()
        guard !bases.isEmpty else { return }
        let agents = try await capableAgents(for: pool, on: app.db)
        let now = try await ClusterClock.read(on: app.db).date
        let removing = bases.filter { base in
            guard base.lastError == nil, let agentID = base.agentId, agents.contains(agentID) else { return false }
            return base.removalRequestedAt.map { now.timeIntervalSince($0) < Self.removalTimeLimit } == true
        }
        guard removing.isEmpty else {
            throw Abort(
                .conflict,
                reason:
                    "Strato is removing its \(removing.count) stored image(s) from the Ceph pool first. "
                    + "Try again in a few seconds. If the key is already revoked, it leaves them behind "
                    + "after \(Int(Self.removalTimeLimit)) seconds.")
        }
        app.logger.warning(
            "Leaving stored images behind in a Ceph namespace, because no agent can remove them",
            metadata: [
                "storagePoolId": .string(poolID.uuidString),
                "images": .array(bases.compactMap(\.id).map { .string(CephVolumeStorage.imageName(volumeId: $0)) }),
            ])
        try await CephImageBase.query(on: app.db).filter(\.$pool.$id == poolID)
            .filter(\.$desiredStatus == .absent).delete()
    }

    // MARK: - Helpers

    /// The online agents that reach the pool and know image bases.
    private func capableAgents(for pool: StoragePool, on db: any Database) async throws -> [String] {
        struct Row: Decodable { let id: UUID }
        let capable = try await sql(db).raw(
            """
            SELECT id FROM agents WHERE site_id = \(bind: pool.$site.id) AND protocol_capabilities::jsonb
                @> to_jsonb(\(bind: AgentProtocolCompatibility.cephImageBase)::text)
            """
        ).all(decoding: Row.self).map(\.id)
        guard !capable.isEmpty else { return [] }
        let instant = try await ClusterClock.read(on: db)
        return try await Agent.query(on: db).filter(\.$id ~~ capable).all()
            .filter { StoragePool.agentCanReach(agent: $0, pool: pool, replicaAgentIds: [], at: instant) }
            .compactMap { $0.id?.uuidString }
            .sorted()
    }

    /// The agents whose new volumes may be waiting for a base. Unless they are
    /// woken, they find it at their next retry.
    private func agentsWaiting(in poolIDs: Set<UUID>, on db: any Database) async throws -> Set<String> {
        guard !poolIDs.isEmpty else { return [] }
        let waiting = try await Volume.query(on: db)
            .filter(\.$pool.$id ~~ Array(poolIDs))
            .filter(\.$sourceImage.$id != nil)
            .filter(\.$observedGeneration == 0)
            .all()
        return Set(waiting.compactMap(\.reconcilerAgentId))
    }

    private func nudge(_ agentIDs: Set<String>) async {
        for agentID in agentIDs.sorted() { await app.agentService.syncDesiredState(agentId: agentID) }
    }

    private func sql(_ db: any Database) throws -> any SQLDatabase {
        guard let sql = db as? any SQLDatabase else {
            throw Abort(.internalServerError, reason: "Ceph image bases require a SQL database")
        }
        return sql
    }
}

extension DesiredStateAssembler {
    /// Bases that this agent imports or removes, as volumes that are never attached.
    func desiredImageBases(
        agentId: String, on db: any Database, imageGrants: inout Set<UUID>
    ) async throws -> [DesiredVolumeState] {
        let bases = try await CephImageBase.query(on: db)
            .filter(\.$agentId == agentId)
            .with(\.$artifact) { $0.with(\.$image) { $0.with(\.$artifacts) } }
            .all()
        guard !bases.isEmpty else { return [] }
        let storages = try await desiredStorages(poolIDs: Set(bases.map(\.$pool.id)), on: db)
        return try bases.compactMap { base in
            guard let storage = storages[base.$pool.id]?.storage else {
                throw Abort(.internalServerError, reason: "A Ceph image base has no storage pool")
            }
            var source: DesiredVolumeSource?
            if base.desiredStatus == .present {
                // An entry without its source would create an empty image.
                guard let artifact = base.artifact, artifact.image.status == .ready,
                    CephImageBaseService.artifact(of: artifact.image, kind: artifact.kind)?.id == artifact.id
                else { return nil }
                source = .image(
                    try VMSpecBuilder.buildImageInfo(from: artifact.image), artifactKind: artifact.kind)
                imageGrants.insert(try artifact.image.requireID())
            }
            return DesiredVolumeState(
                volumeId: try base.requireID(),
                desiredStatus: base.desiredStatus,
                generation: base.generation,
                // The image decides the size. An agent only ever grows a volume
                // to its desired size, so the smallest one leaves it alone.
                sizeBytes: 1,
                format: VolumeFormat.raw.rawValue,
                storage: storage,
                source: source)
        }
    }

    /// The bases that new volumes can clone, by pool and artifact.
    func usableImageBases(
        for volumes: [Volume], on db: any Database
    ) async throws -> [CephImageBaseKey: (id: UUID, ready: Bool)] {
        let poolIDs = Set(volumes.filter { $0.$sourceImage.id != nil }.compactMap(\.$pool.id))
        guard !poolIDs.isEmpty else { return [:] }
        let bases = try await CephImageBase.query(on: db)
            .filter(\.$pool.$id ~~ Array(poolIDs))
            .filter(\.$desiredStatus == .present)
            .filter(\.$agentId != nil)
            .filter(\.$lastError == nil)
            .all()
        return Dictionary(
            uniqueKeysWithValues: try bases.compactMap { base in
                guard let artifactID = base.$artifact.id else { return nil }
                return (
                    CephImageBaseKey(poolID: base.$pool.id, artifactID: artifactID),
                    (id: try base.requireID(), ready: base.ready)
                )
            })
    }
}

struct CephImageBaseKey: Hashable {
    let poolID: UUID
    let artifactID: UUID
}
