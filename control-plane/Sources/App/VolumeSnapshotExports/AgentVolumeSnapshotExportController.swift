import Fluent
import Foundation
import StratoShared
import Vapor

/// The files of exported volume snapshots, on their way from and to agents
/// (`VolumeSnapshotExportRoutes`).
///
/// An agent proves who it is with its SVID. It can write only for a snapshot
/// that is placed on it and wanted in object storage, and read only what a
/// volume placed on it is being created from.
struct AgentVolumeSnapshotExportController: RouteCollection {
    /// Agents cut files at 256 MiB. This is far above it, and below what the
    /// object stores take in one object.
    static let maximumPartBytes: Int64 = 4 << 30

    func boot(routes: any RoutesBuilder) throws {
        let attempt = routes.grouped("agent", "volume-snapshots", ":snapshotID", "exports", ":attemptID")
        attempt.on(.PUT, "parts", ":number", body: .stream, use: receivePart)
        attempt.put(use: completeAttempt)
        let source = routes.grouped("agent", "volumes", ":volumeID", "source")
        source.get(use: sourceManifest)
        source.get("parts", ":number", use: sourcePart)
    }

    /// Whether `path` is one of the routes above. The middlewares that let agent
    /// routes through without a user session ask here.
    static func serves(path: String) -> Bool {
        let components = path.split(separator: "/")
        guard components.count >= 4, components[0] == "agent" else { return false }
        return components[1] == "volume-snapshots" && components[3] == "exports"
            || components[1] == "volumes" && components[3] == "source"
    }

    func receivePart(req: Request) async throws -> HTTPStatus {
        let agentID = try await callingAgent(req)
        let (snapshotID, attemptID) = try exportAttempt(req)
        let number = try partNumber(req)
        // The agent repeats a refused upload after a while. By then the one whose
        // connection it lost has ended.
        let uploads = req.application.volumeSnapshotUploads
        guard uploads.begin(snapshotID) else {
            throw Abort(.serviceUnavailable, reason: "Another file of this snapshot is being uploaded")
        }
        defer { uploads.end(snapshotID) }
        guard
            let admitted = try await VolumeSnapshotExportService.admitPart(
                number, attemptID: attemptID, snapshotID: snapshotID, agentID: agentID, on: req.db)
        else { throw VolumeSnapshotExportService.notWanted }
        // Now rather than with the next sweep, so that they don't pile up.
        await ImageObjectCleanup.attempt(admitted.replaced, app: req.application)

        let upload = admitted.upload
        let objectID = UUID()
        let key = VolumeSnapshotExportService.objectKey(
            projectID: upload.project_id, exportID: upload.id, objectID: objectID)
        let store = req.application.imageObjectStore
        let stored = try await store.receive(
            req.body, key: key, maximumBytes: min(Self.maximumPartBytes, admitted.maximumBytes))

        let replaced: [ImageObjectCleanup.Intent]?
        do {
            replaced = try await VolumeSnapshotExportService.record(
                .init(
                    attemptID: attemptID, number: number, objectID: objectID, sizeBytes: stored.size,
                    sha256: stored.sha256),
                snapshotID: snapshotID, agentID: agentID, on: req.db)
        } catch {
            try? await store.delete(key: key)
            throw error
        }
        guard let replaced else {
            try? await store.delete(key: key)
            throw VolumeSnapshotExportService.notWanted
        }
        await ImageObjectCleanup.attempt(replaced, app: req.application)
        return .noContent
    }

    func completeAttempt(req: Request) async throws -> HTTPStatus {
        let agentID = try await callingAgent(req)
        let (snapshotID, attemptID) = try exportAttempt(req)
        guard let bytes = req.body.data,
            let attempt = try? WireProtocol.makeDecoder().decode(
                ExportedSnapshotAttempt.self, from: Data(bytes.readableBytesView))
        else { throw Abort(.badRequest, reason: "The body must hold a partCount and incremental") }
        try await VolumeSnapshotExportService.complete(
            attempt, id: attemptID, snapshotID: snapshotID, agentID: agentID, on: req.db)
        req.logger.info(
            "Volume snapshot exported",
            metadata: [
                "snapshotId": .string(snapshotID.uuidString),
                "files": .stringConvertible(attempt.partCount),
                "incremental": .stringConvertible(attempt.incremental),
            ])
        return .noContent
    }

    func sourceManifest(req: Request) async throws -> Response {
        let (_, exportID) = try await source(req)
        guard let size = try await VolumeSnapshotExportService.volumeSize(of: exportID, on: req.db) else {
            throw Abort(.notFound)
        }
        let parts = try await VolumeSnapshotExportService.parts(of: exportID, on: req.db)
        let manifest = ExportedSnapshotManifest(
            volumeSizeBytes: size, parts: parts.map { .init(sizeBytes: $0.size_bytes, sha256: $0.sha256) })
        let response = Response(body: .init(data: try WireProtocol.makeEncoder().encode(manifest)))
        response.headers.contentType = .json
        return response
    }

    func sourcePart(req: Request) async throws -> Response {
        let (volumeID, exportID) = try await source(req)
        let number = try partNumber(req)
        let parts = try await VolumeSnapshotExportService.parts(of: exportID, on: req.db)
        guard parts.indices.contains(number) else {
            throw Abort(.notFound, reason: "The export has no such file")
        }
        try await VolumeSnapshotExportService.sourceWasRead(byVolume: volumeID, on: req.db)
        return try await req.application.imageObjectStore.stream(
            key: parts[number].key, filename: "part-\(number).rbd-diff", on: req)
    }

    // MARK: - Helpers

    private func source(_ req: Request) async throws -> (volumeID: UUID, exportID: UUID) {
        let agentID = try await callingAgent(req)
        let volumeID = try req.requireUUIDParameter("volumeID", reason: "Invalid volume ID")
        guard
            let exportID = try await VolumeSnapshotExportService.source(
                ofVolume: volumeID, agentID: agentID, on: req.db)
        else {
            throw Abort(.notFound, reason: "This agent is not creating such a volume from an exported snapshot")
        }
        return (volumeID, exportID)
    }

    private func exportAttempt(_ req: Request) throws -> (snapshotID: UUID, attemptID: UUID) {
        (
            try req.requireUUIDParameter("snapshotID", reason: "Invalid snapshot ID"),
            try req.requireUUIDParameter("attemptID", reason: "Invalid attempt ID")
        )
    }

    private func partNumber(_ req: Request) throws -> Int {
        guard let number = req.parameters.get("number", as: Int32.self), number >= 0 else {
            throw Abort(.badRequest, reason: "Invalid file number")
        }
        return Int(number)
    }

    private func callingAgent(_ req: Request) async throws -> String {
        guard AgentMTLSAuthenticator.hasClientCertificate(req) else {
            throw Abort(.unauthorized, reason: "Snapshot transfers require an agent client certificate")
        }
        let caller = try await AgentMTLSAuthenticator.authenticateAgent(req: req).identity
        guard
            let agentID = try await Agent.query(on: req.db)
                .filter(\.$trustDomain == caller.trustDomain).filter(\.$name == caller.name)
                .first()?.id
        else { throw Abort(.forbidden, reason: "No agent is registered for this identity") }
        return agentID.uuidString
    }
}
