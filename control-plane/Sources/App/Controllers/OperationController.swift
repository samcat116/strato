import Fluent
import Vapor
import StratoShared

/// Read API for asynchronous resource operations (issue #259).
///
/// Since ADR 0001 stage 4 (STR-147), lifecycle mutations are a compatibility
/// façade synthesized from `resource_events` plus resource conditions. STR-79
/// adds recorded VM commands under the same response shape, backed by a small
/// command-status row and a cold result side table because command completion
/// is not desired-state convergence.
///
/// It is also the *supported* way to follow a **delete** to completion, for the
/// one thing conditions cannot express: a delete succeeds by its resource
/// ceasing to exist, and a client polling the resource sees a `404` that means
/// deleted, never-existed and not-authorized alike. Here the authorization is
/// done for the caller and the answer comes from the terminal event the reap
/// appended, so `succeeded` is a positive record rather than an inference.
///
/// Per-resource history lives under `GET /api/vms/:vmID/operations`.
struct OperationController: RouteCollection {
    func boot(routes: any RoutesBuilder) throws {
        let operations = routes.grouped("api", "operations")
        operations.get(":operationID", use: show)
    }

    func show(req: Request) async throws -> OperationResponse {
        let user = try req.auth.require(User.self)

        let operationID = try req.requireUUIDParameter("operationID", reason: "Invalid operation ID")

        if let execution = try await VMCommandExecution.find(operationID, on: req.db) {
            try await authorizeCommandExecution(execution, for: user, req: req)
            return try await execution.operationResponse(on: req.db)
        }

        // The id names a recorded mutation. Only `.requested` rows are
        // addressable: a terminal row is the evidence a request's verdict is
        // read from, not an operation in its own right, and answering for its
        // id would report one mutation under two ids.
        guard let event = try await ResourceEvent.find(operationID, on: req.db),
            event.phase == .requested
        else {
            throw Abort(.notFound)
        }

        try await authorize(
            resourceKind: event.resourceKind, resourceID: event.resourceID,
            projectID: event.projectID,
            initiatedBy: event.actorType == .user && event.actorID == user.id,
            req: req)
        return try await OperationFacade.response(for: event, on: req.db)
    }

    /// Captured output can contain guest secrets and is therefore part of the
    /// root-level command privilege, not ordinary VM visibility. The actor may
    /// always poll the command they initiated, as long as their credential covers
    /// `vm:runCommand` where the command ran; every other caller must still hold
    /// `vm:runCommand` on the VM at read time.
    private func authorizeCommandExecution(
        _ execution: VMCommandExecution, for user: User, req: Request
    ) async throws {
        if execution.actorType == .user, execution.actorID == user.id {
            try await req.authorizeOwnOperation(
                requiring: "vm:runCommand",
                on: IAMNode(type: .virtualMachine, id: execution.vmID), projectID: execution.projectID)
            return
        }
        _ = try await req.authorizedVM(execution.vmID, action: "vm:runCommand")
    }

    /// Visibility follows the resource's `read` permission while it exists —
    /// each resource kind supplies its own check. A delete outlives the row it
    /// removes, so once the resource is gone this falls back to initiator
    /// visibility (the client polling its own delete to completion).
    private func authorize(
        resourceKind: OperationResourceKind,
        resourceID: UUID,
        projectID: UUID?,
        initiatedBy isInitiator: Bool,
        req: Request
    ) async throws {
        switch resourceKind {
        case .virtualMachine:
            if try await VM.find(resourceID, on: req.db) != nil {
                _ = try await req.authorizedVM(resourceID, action: "vm:read")
                return
            }
        case .sandbox:
            if try await Sandbox.find(resourceID, on: req.db) != nil {
                _ = try await req.authorizedSandbox(resourceID, action: "sandbox:read")
                return
            }
        case .volume:
            if try await Volume.find(resourceID, on: req.db) != nil {
                _ = try await req.authorizedVolume(resourceID, action: "volume:read")
                return
            }
        // Snapshot artifacts (STR-150) authorize against their own Cedar node,
        // exactly as their `GET`/`DELETE` handlers do.
        case .volumeSnapshot:
            if try await VolumeSnapshot.find(resourceID, on: req.db) != nil {
                guard
                    try await req.can(
                        "volume:read", on: IAMNode(type: .volumeSnapshot, id: resourceID))
                else {
                    throw Abort(.notFound)
                }
                return
            }
        case .vmCheckpoint:
            if try await VMSnapshot.find(resourceID, on: req.db) != nil {
                guard
                    try await req.can("vm:read", on: IAMNode(type: .vmSnapshot, id: resourceID))
                else {
                    throw Abort(.notFound)
                }
                return
            }
        case .sandboxSnapshot:
            if try await SandboxSnapshot.find(resourceID, on: req.db) != nil {
                guard
                    try await req.can(
                        "sandbox:read", on: IAMNode(type: .sandboxSnapshot, id: resourceID))
                else {
                    throw Abort(.notFound)
                }
                return
            }
        }

        // The resource is gone, so there is no node of its own left to evaluate
        // against. Two things can still make the record visible: the initiator
        // sees their own mutation by row scoping, and an admin sees it through
        // the platform node, which stands in for a resource with no owner.
        if isInitiator {
            try await req.authorizeOwnOperation(
                on: IAMNode(type: resourceKind.nodeType, id: resourceID), projectID: projectID)
            return
        }
        guard try await req.can("operation:read", on: .platform) else {
            throw Abort(.notFound)
        }
    }
}
