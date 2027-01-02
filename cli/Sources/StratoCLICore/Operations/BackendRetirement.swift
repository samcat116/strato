import Foundation
import StratoAPIClient

/// Never fall back to ordinary DELETE, including when talking to an older server.
public func retireBackend(
    loadBalancer: String, backend: String, graceSeconds: Int, timeout: Double, client: any APIProtocol,
    sleeper: @escaping @Sendable (Double) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
) async throws {
    guard (1...3600).contains(graceSeconds) else {
        throw CLIError.config("--grace-seconds must be between 1 and 3600.")
    }
    let deadline = try PollingDeadline(
        timeout: timeout,
        message: "Retirement polling timed out. Check backend membership before retrying an in-flight request.")
    try await deadline.run {
        let current = try await client.getLoadBalancer(path: .init(loadBalancerId: loadBalancer)).ok.body.json
        while true {
            try deadline.check()
            let result = try await client.retireLoadBalancerBackend(
                path: .init(loadBalancerId: loadBalancer, backendId: backend),
                query: .init(generation: current.generation, graceSeconds: graceSeconds))
            if case .noContent = result { return }
            _ = try result.accepted
            try await deadline.pause(2, using: sleeper)
        }
    }
}
