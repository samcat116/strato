import Fluent
import Foundation
import Vapor

struct MigrateVMRequest: Content {
    /// The agent to move to. Omitted, the scheduler picks one.
    var targetAgentId: UUID?
}

struct CancelVMMigrationRequest: Content {
    /// The caller's word that the target host is off for good, for a move that
    /// waits for its answer. See `VMMigrationService.cancel`.
    var targetIsGone: Bool?
}

struct VMMigrationResponse: Content {
    let id: UUID
    let vmId: UUID
    let sourceAgentId: UUID
    let targetAgentId: UUID
    let status: VMMigrationStatus
    /// Why a move failed, or is about to.
    let error: String?
    let requestedById: UUID?
    let transferredBytes: Int64?
    let remainingBytes: Int64?
    let downtimeMs: Int64?
    let createdAt: Date?
    let finishedAt: Date?

    init(_ migration: VMMigration) throws {
        id = try migration.requireID()
        vmId = migration.$vm.id
        sourceAgentId = migration.sourceAgentID
        targetAgentId = migration.targetAgentID
        status = migration.status
        error = migration.error
        requestedById = migration.requestedByID
        transferredBytes = migration.transferredBytes
        remainingBytes = migration.remainingBytes
        downtimeMs = migration.downtimeMs
        createdAt = migration.createdAt
        finishedAt = migration.finishedAt
    }

    func accepted() throws -> Response {
        let response = Response(status: .accepted)
        try response.content.encode(self)
        return response
    }
}

/// Live migration (STR-13, ADR 0015). A move is a change of placement, not of
/// what the user wants from the VM, so it is a resource of its own instead of a
/// new generation of the VM.
extension VMController {
    /// POST /api/vms/:vmID/migrate
    func migrate(req: Request) async throws -> Response {
        let user = try req.requireActingUser("Moving a VM")
        let vmID = try req.requireUUIDParameter("vmID", reason: "Invalid VM ID")
        _ = try await req.authorizedVM(vmID, action: "vm:migrate")
        let targetAgentID =
            req.body.data == nil ? nil : try req.content.decode(MigrateVMRequest.self).targetAgentId
        if let targetAgentID {
            guard try await req.can("agent:read", on: IAMNode(type: .agent, id: targetAgentID)) else {
                throw Abort(.notFound, reason: "Target agent not found")
            }
        }
        let migration = try await VMMigrationService(app: req.application).start(
            vmID: vmID, targetAgentID: targetAgentID, requestedByID: user.requireID(), on: req.db)
        return try VMMigrationResponse(migration).accepted()
    }

    /// GET /api/vms/:vmID/migrations, newest first.
    func listMigrations(req: Request) async throws -> PagedResponse<VMMigrationResponse> {
        let paging = try ListPaging.decode(from: req)
        let vmID = try req.requireUUIDParameter("vmID", reason: "Invalid VM ID")
        _ = try await req.authorizedVM(vmID, action: "vm:read")
        let migrations = try await VMMigration.query(on: req.db).filter(\.$vm.$id == vmID)
            .sort(\.$createdAt, .descending).sort(\.$id, .descending).all()
        return paging.page(try migrations.map(VMMigrationResponse.init))
    }

    /// GET /api/vms/:vmID/migrations/:migrationID
    func showMigration(req: Request) async throws -> VMMigrationResponse {
        try VMMigrationResponse(await fetchMigration(req: req, action: "vm:read"))
    }

    /// POST /api/vms/:vmID/migrations/:migrationID/cancel
    func cancelMigration(req: Request) async throws -> Response {
        _ = try req.requireActingUser("Cancelling a VM's move")
        let migration = try await fetchMigration(req: req, action: "vm:migrate")
        let targetIsGone =
            req.body.data == nil
            ? false : try req.content.decode(CancelVMMigrationRequest.self).targetIsGone ?? false
        if targetIsGone {
            // Vouching for a host is its operator's call, not the VM owner's.
            guard try await req.can("agent:manage", on: IAMNode(type: .agent, id: migration.targetAgentID)) else {
                throw Abort(.forbidden, reason: "Only someone who manages the target host can say that it is gone.")
            }
        }
        let cancelled = try await VMMigrationService(app: req.application).cancel(
            migration.requireID(), targetIsGone: targetIsGone, on: req.db)
        return try VMMigrationResponse(cancelled).accepted()
    }

    private func fetchMigration(req: Request, action: String) async throws -> VMMigration {
        let vmID = try req.requireUUIDParameter("vmID", reason: "Invalid VM ID")
        let migrationID = try req.requireUUIDParameter("migrationID", reason: "Invalid migration ID")
        _ = try await req.authorizedVM(vmID, action: action)
        guard let migration = try await VMMigration.find(migrationID, on: req.db), migration.$vm.id == vmID else {
            throw Abort(.notFound, reason: "Migration not found")
        }
        return migration
    }
}
