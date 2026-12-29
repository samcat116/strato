import Fluent
import Foundation
import StratoShared
import Vapor

/// Snapshot mobility handlers (issue #428), registered by
/// `SandboxController.boot`: the user-facing export endpoint, and the
/// artifact-transfer routes agents stream through.
///
/// Transfer routes are agent routes first: like image downloads (issue #493)
/// they authenticate the SPIFFE SVID forwarded by the Envoy mTLS sidecar
/// (`AgentMTLSAuthenticator`; see the `AuthorizationMiddleware` carve-out).
/// An agent reaches only what its own desired state asks of it (#1945): it
/// uploads the export of a snapshot it holds, once, and downloads a snapshot
/// that a sandbox placed on it restores or was forked from. Bytes flow through
/// the control plane into `imageObjectStore` — agents never talk to the store
/// directly.
///
/// The download also serves people (STR-400), under `sandbox:export` and the
/// credential fence. Uploads stay agent-only.
extension SandboxController {

    // MARK: - Export

    /// POST /api/sandboxes/:sandboxID/snapshots/:snapshotID/export
    ///
    /// Asks for a copy of a ready snapshot's artifacts to exist in
    /// control-plane object storage, making the checkpoint durable against
    /// agent loss and eligible for cross-agent restore and fork.
    ///
    /// A **placement fact**, not a verb, since STR-150: the request sets
    /// `exportDesired` on the snapshot's row, the desired entry carries the
    /// upload slots to the agent, and the agent converges by streaming each
    /// artifact through the upload route below. `202` + the snapshot's
    /// `conditions`, which stay unconverged until every artifact has an
    /// integrity record the control plane computed itself.
    ///
    /// Exporting again is idempotent: a complete copy is kept as it is, and an
    /// incomplete one is uploaded again to the same deterministic keys.
    func exportSnapshot(req: Request) async throws -> Response {
        let actor = try req.requireMutationActor()
        let sandbox = try await fetchSandboxWithAction(req: req, action: "sandbox:read")
        let snapshot = try await fetchSnapshot(req: req, sandbox: sandbox)
        let snapshotID = try snapshot.requireID()
        let sandboxID = try sandbox.requireID()

        // `export`, not `read`: this copies the whole archive into project
        // storage and occupies the snapshot's agent for the duration, so it
        // is a mutation, not a view. Gating it on `read` let any project
        // viewer trigger unbounded writes (issue #428 review).
        let canExport = try await req.can(
            "sandbox:export", on: IAMNode(type: .sandboxSnapshot, id: snapshotID))
        guard canExport else {
            throw Abort(.forbidden, reason: "You don't have permission to export this snapshot")
        }

        guard snapshot.isReady else {
            throw Abort(
                .conflict,
                reason: "Snapshot cannot be exported in status '\(snapshot.status.rawValue)'")
        }
        guard let agentId = snapshot.agentId else {
            throw Abort(
                .conflict,
                reason: "Snapshot has no owning agent; its artifacts are unreachable")
        }
        try await SnapshotArtifactMutation.requireCaptureCapableAgent(
            agentId, kind: .sandboxSnapshot, app: req.application)

        let accepted = try await req.db.transaction { db -> ResourceMutation.Accepted in
            // The sandbox before the lineage, in the order a restore takes them.
            try await snapshot.keepParent(on: db)
            try await Self.lockSnapshotLineage([snapshotID], on: db)
            guard let current = try await SandboxSnapshot.find(snapshotID, on: db), current.isReady
            else {
                throw Abort(.conflict, reason: "Snapshot is no longer exportable")
            }
            // The exported copy is a second copy of the same bytes and draws
            // its own storage from the project's pool (issue #428). Reserve it
            // here, in the mutation's transaction, so a doomed export is
            // rejected before it occupies an agent — but skip it when a
            // complete copy already exists, since exporting again adds nothing.
            if !current.isExported {
                let project = try await current.project(on: db)
                try await QuotaEnforcementService.reserveSnapshotStorage(
                    for: project, environment: current.environment,
                    size: current.exportSize ?? current.size ?? 0, on: db)
            }
            return try await SnapshotArtifactMutation.requestExport(
                snapshot, actor: actor, idempotencyContext: req.idempotencyContext,
                on: db, app: req.application)
        }

        req.logger.info(
            "Sandbox snapshot export accepted",
            metadata: [
                "strato.sandbox.id": .string(sandboxID.uuidString),
                "snapshot_id": .string(snapshotID.uuidString),
                "strato.agent.id": .string(agentId),
            ])
        return try AcceptedMutation(SandboxSnapshotResponse(from: snapshot), accepted)
            .acceptedResponse()
    }

    // MARK: - Artifact transfer (agent mTLS routes)

    /// PUT /api/sandboxes/:sandboxID/snapshots/:snapshotID/artifacts/:artifactKind
    ///
    /// One exported artifact's bytes, streamed as the raw request body into
    /// object storage. Size and SHA-256 are computed here, from the bytes
    /// actually stored — never agent-supplied — and recorded on the snapshot
    /// row for later download verification. The running export operation
    /// stamps `exportedAt` once every artifact has arrived.
    ///
    /// Only the agent that holds the snapshot may upload, and only until the
    /// copy is complete. After that the copy is final: other hosts restore and
    /// fork from it, trusting the checksums recorded here, so nobody may replace
    /// it, its own host included (#1945).
    func uploadSnapshotArtifact(req: Request) async throws -> HTTPStatus {
        let (snapshot, kind, agentID) = try await authenticatedSnapshotArtifactRequest(req: req)
        let snapshotID = try snapshot.requireID()
        guard snapshot.agentId == agentID, snapshot.exportDesired else {
            throw Abort(.forbidden, reason: "No export of this snapshot is wanted from this agent")
        }
        guard !snapshot.isExported else { throw Self.exportComplete }
        let key = SandboxSnapshotObjectKey.artifact(
            projectId: snapshot.$project.id, snapshotId: snapshotID, kind: kind)

        // No single artifact can legitimately exceed the whole export; double it
        // for filesystem rounding, with a floor for rows whose size estimate was
        // small.
        let (bound, overflow) = (snapshot.exportSize ?? snapshot.size ?? 0).multipliedReportingOverflow(by: 2)
        let maxBytes = overflow ? Int64.max : max(bound, Int64(1) << 30)

        let store = req.application.imageObjectStore
        let (size, sha256) = try await store.receive(req.bodyChunks, key: key, maximumBytes: maxBytes)

        // Record the integrity entry. Agents upload sequentially, so this
        // read-modify-write never races itself; a lost entry only means the
        // export completeness check fails closed.
        guard let current = try await SandboxSnapshot.find(snapshotID, on: req.db) else {
            try? await store.delete(key: key)
            throw Abort(.notFound, reason: "Snapshot no longer exists")
        }
        var artifacts = current.exportedArtifacts ?? []
        artifacts.removeAll { $0.kind == kind }
        artifacts.append(
            SandboxSnapshotExportedArtifact(kind: kind, sizeBytes: size, sha256: sha256))
        current.exportedArtifacts = artifacts
        // Completion is decided here now, not by an export operation's
        // background half (STR-150). The rule is unchanged and deliberately
        // strict: the copy is complete when *this route* has hashed every
        // artifact kind, never when an agent said it finished uploading. That
        // is what makes `exportedAt` safe to authorize a cross-agent restore
        // against — and moving the check to the last PUT is what removes the
        // one remaining reason for the export RPC to exist.
        let recorded = Set(artifacts.map(\.kind))
        if current.exportedAt == nil,
            SandboxSnapshotArtifactKind.knownCases.allSatisfy({ recorded.contains($0) })
        {
            current.exportedAt = Date()
        }
        try await current.save(on: req.db)

        req.logger.info(
            "Sandbox snapshot artifact stored",
            metadata: [
                "snapshot_id": .string(snapshotID.uuidString),
                "kind": .string(kind.protocolValue),
                "size": .stringConvertible(size),
            ])
        return .ok
    }

    /// GET /api/sandboxes/:sandboxID/snapshots/:snapshotID/artifacts/:artifactKind
    ///
    /// Streams one exported artifact back, range-aware via the object store, to
    /// an importing agent or to a person who may export the snapshot.
    ///
    /// A request with a client certificate that doesn't verify is refused and
    /// never tried as a person's: it is a spoofing attempt, not a browser.
    func downloadSnapshotArtifact(req: Request) async throws -> Response {
        if AgentMTLSAuthenticator.hasClientCertificate(req) {
            let (snapshot, kind, agentID) = try await authenticatedSnapshotArtifactRequest(req: req)
            guard try await Self.agent(agentID, restoresFrom: snapshot.requireID(), on: req.db) else {
                throw Abort(.forbidden, reason: "No sandbox on this agent restores from this snapshot")
            }
            return try await streamArtifact(kind, of: snapshot, filename: kind.filename, req: req)
        }

        // The middleware lets this path through for agents, so anybody can get
        // here. Ask who it is before saying whether the snapshot exists.
        _ = try req.requireActingPrincipal()

        // These files hold everything the guest had in memory, so reading a
        // snapshot isn't enough: it takes the action that makes the copy.
        // Reads usually leave no audit event. Taking a copy of a guest's
        // memory should, and so should trying to.
        req.alwaysAudited = true
        let (snapshot, kind) = try await requestedSnapshotArtifact(req: req)
        try await req.authorize(
            "sandbox:export", on: IAMNode(type: .sandboxSnapshot, id: snapshot.requireID()))
        guard snapshot.isExported else {
            throw Abort(.conflict, reason: "Export the snapshot before downloading its files")
        }
        // The same rule as a fork: a private key in that memory must not
        // reach anyone else while its certificate is still valid (STR-382).
        try snapshot.requireCredentialFenceOpen(
            at: try await ClusterClock.read(on: req.db).date, toBe: .downloaded)

        // Quotes and separators in a name can't be allowed into the header.
        let allowed = CharacterSet(
            charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.")
        let name = String(snapshot.name.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" })
        return try await streamArtifact(kind, of: snapshot, filename: "\(name)-\(kind.filename)", req: req)
    }

    private func streamArtifact(
        _ kind: SandboxSnapshotArtifactKind, of snapshot: SandboxSnapshot, filename: String, req: Request
    ) async throws -> Response {
        guard snapshot.exportedArtifact(for: kind) != nil else {
            throw Abort(.notFound, reason: "Artifact '\(kind.protocolValue)' has not been exported")
        }
        let key = SandboxSnapshotObjectKey.artifact(
            projectId: snapshot.$project.id, snapshotId: try snapshot.requireID(), kind: kind)
        return try await req.application.imageObjectStore.stream(key: key, filename: filename, on: req)
    }

    /// Shared preflight for an agent's transfers in both directions:
    /// authenticate the caller's SVID from the forwarded client certificate,
    /// find its agent, then load the snapshot. Authentication first — an
    /// unauthenticated caller learns nothing about which snapshot IDs exist.
    /// What the agent may do with the snapshot is for the caller to check.
    private func authenticatedSnapshotArtifactRequest(
        req: Request
    ) async throws -> (SandboxSnapshot, SandboxSnapshotArtifactKind, agentID: String) {
        guard AgentMTLSAuthenticator.hasClientCertificate(req) else {
            throw Abort(
                .unauthorized,
                reason: "Snapshot artifact transfer requires agent mTLS authentication")
        }
        let agent = try await AgentMTLSAuthenticator.authenticateAgent(req: req)
        // By the full identity, not the bare name: two organizations may each
        // run an `agent-1`.
        guard
            let agentID = try await Agent.query(on: req.db)
                .filter(\.$trustDomain == agent.identity.trustDomain)
                .filter(\.$name == agent.identity.name)
                .first()?.id
        else { throw Abort(.forbidden, reason: "No agent is registered for this identity") }
        let (snapshot, kind) = try await requestedSnapshotArtifact(req: req)
        let snapshotID = try snapshot.requireID()
        req.logger.info(
            "Agent snapshot artifact transfer authenticated",
            metadata: [
                "strato.agent.identity": .string(agent.identity.key),
                "snapshot_id": .string(snapshotID.uuidString),
                "kind": .string(kind.protocolValue),
                "method": .string(req.method.rawValue),
            ])
        return (snapshot, kind, agentID.uuidString)
    }

    private static let exportComplete = Abort(
        .conflict, reason: "The export of this snapshot is complete and can't be replaced")

    /// Whether a sandbox placed on this agent was forked from the snapshot or is
    /// to be rewound to it. These are the two cases in which
    /// `DesiredStateAssembler` sends the agent the snapshot's download paths.
    private static func agent(
        _ agentID: String, restoresFrom snapshotID: UUID, on db: any Database
    ) async throws -> Bool {
        try await Sandbox.query(on: db)
            .filter(\.$hypervisorId == agentID)
            .group(.or) {
                $0.filter(\.$restoredFromSnapshotId == snapshotID).filter(\.$restoreSnapshotID == snapshotID)
            }
            .first() != nil
    }

    /// The snapshot and artifact kind the path names.
    private func requestedSnapshotArtifact(
        req: Request
    ) async throws -> (SandboxSnapshot, SandboxSnapshotArtifactKind) {
        let sandboxID = try req.requireUUIDParameter("sandboxID", reason: "Invalid snapshot artifact path")
        let snapshotID = try req.requireUUIDParameter("snapshotID", reason: "Invalid snapshot artifact path")
        guard let kindRaw = req.parameters.get("artifactKind"),
            let kind = SandboxSnapshotArtifactKind(rawValue: kindRaw)
        else {
            throw Abort(.badRequest, reason: "Invalid snapshot artifact path")
        }
        guard let snapshot = try await SandboxSnapshot.find(snapshotID, on: req.db),
            snapshot.$sandbox.id == sandboxID
        else {
            throw Abort(.notFound, reason: "Snapshot not found")
        }
        return (snapshot, kind)
    }
}
