import Fluent
import Vapor

extension Request {
    /// Requires a canonical agent action, including the system-admin-only
    /// repair path for legacy agents that have no organization scope.
    func requireAgentAction(_ action: String, on agent: Agent) async throws {
        guard agent.organizationScope != nil else {
            try await requirePlatformAction(action, "This agent has no owning organization")
            return
        }
        try await authorize(
            action, on: IAMNode(type: .agent, id: try agent.requireID()),
            "You don't have '\(action)' access on this agent")
    }
}
