import Fluent
import Foundation
import Vapor

struct AgentDrainResponse: Content {
    let agentId: UUID
    let cordoned: Bool
    /// Nil when nobody has asked for the host to be emptied.
    let status: AgentDrainStatus?
    let requestedById: UUID?
    let startedAt: Date?
    let endedAt: Date?
    let workloads: [AgentDrainWorkload]
}

/// Taking a host out of use for a while (#2133).
///
/// Everything here takes `agent:manage`, which is refused to an organization's
/// admins while the host has other organizations' workloads.
extension AgentController {
    /// POST /api/agents/:agentId/actions/cordon
    func cordonAgent(req: Request) async throws -> HTTPStatus {
        try await setCordoned(true, req: req)
    }

    /// POST /api/agents/:agentId/actions/uncordon
    func uncordonAgent(req: Request) async throws -> HTTPStatus {
        try await setCordoned(false, req: req)
    }

    private func setCordoned(_ cordoned: Bool, req: Request) async throws -> HTTPStatus {
        let agentID = try await managedAgent(req).requireID()
        try await AgentDrainService(app: req.application).setCordoned(cordoned, agentID: agentID, on: req.db)
        return .noContent
    }

    /// GET /api/agents/:agentId/drain
    ///
    /// Before a drain it says what one would do.
    func showAgentDrain(req: Request) async throws -> AgentDrainResponse {
        try await drainResponse(for: managedAgent(req), req: req)
    }

    /// POST /api/agents/:agentId/actions/drain
    func drainAgent(req: Request) async throws -> Response {
        let agentID = try await managedAgent(req).requireID()
        let service = AgentDrainService(app: req.application)
        try await service.start(agentID: agentID, requestedByID: req.actingUserID, on: req.db) {
            try await req.allowedVMs($0, "vm:migrate")
        }
        await service.advance(agentID: agentID)
        return try await currentDrain(of: agentID, req: req).encodeResponse(status: .accepted, for: req)
    }

    /// DELETE /api/agents/:agentId/actions/drain
    func stopAgentDrain(req: Request) async throws -> AgentDrainResponse {
        let agentID = try await managedAgent(req).requireID()
        try await AgentDrainService(app: req.application).stop(agentID: agentID, on: req.db)
        return try await currentDrain(of: agentID, req: req)
    }

    private func managedAgent(_ req: Request) async throws -> Agent {
        let agentID = try req.requireUUIDParameter("agentId", reason: "Invalid agent ID")
        guard let agent = try await Agent.find(agentID, on: req.db) else {
            throw Abort(.notFound, reason: "Agent not found")
        }
        try await req.requireAgentAction("agent:manage", on: agent)
        return agent
    }

    private func currentDrain(of agentID: UUID, req: Request) async throws -> AgentDrainResponse {
        guard let agent = try await Agent.find(agentID, on: req.db) else {
            throw Abort(.notFound, reason: "Agent not found")
        }
        return try await drainResponse(for: agent, req: req)
    }

    private func drainResponse(for agent: Agent, req: Request) async throws -> AgentDrainResponse {
        var workloads = try await AgentDrainService(app: req.application).workloads(of: agent, on: req.db) {
            try await req.allowedVMs($0, "vm:migrate")
        }
        let vms = workloads.filter { $0.kind == .virtualMachine }.map(\.id)
        let sandboxes = workloads.filter { $0.kind == .sandbox }.map { IAMNode(type: .sandbox, id: $0.id) }
        let readable = try await req.allowedVMs(vms, "vm:read")
            .union(req.canFilter("sandbox:read", on: sandboxes).map(\.id))
        for index in workloads.indices where !readable.contains(workloads[index].id) {
            workloads[index].name = nil
            workloads[index].projectId = nil
            // It can name one of the workload's volumes.
            if workloads[index].reason != nil { workloads[index].reason = "You do not have permission to see why." }
        }
        return AgentDrainResponse(
            agentId: try agent.requireID(), cordoned: agent.cordoned, status: agent.drainStatus,
            requestedById: agent.drainRequestedByID, startedAt: agent.drainStartedAt, endedAt: agent.drainEndedAt,
            workloads: workloads)
    }
}

extension Request {
    fileprivate func allowedVMs(_ ids: [UUID], _ action: String) async throws -> Set<UUID> {
        Set(try await canFilter(action, on: ids.map { IAMNode(type: .virtualMachine, id: $0) }).map(\.id))
    }
}
