import Foundation
import Vapor

/// Idempotency rows outlive their sandbox. Neither the cached authorization
/// decision nor the caller's original credential is authority to disclose
/// environment values on replay. Strip values before decoding a cached DTO,
/// including rows written before envValuesHidden was introduced.
enum SandboxCachedMutationResponse {
    static func redactingEnvironment(in body: Data, batch: Bool = false) throws -> Data {
        guard var envelope = try JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            throw Abort(.internalServerError, reason: "The cached sandbox response is unsupported")
        }
        if batch {
            guard let forks = envelope["forks"] as? [[String: Any]] else {
                throw Abort(.internalServerError, reason: "The cached sandbox response is unsupported")
            }
            envelope["forks"] = try forks.map(redact)
        } else {
            envelope = try redact(envelope)
        }
        return try JSONSerialization.data(withJSONObject: envelope)
    }

    private static func redact(_ mutation: [String: Any]) throws -> [String: Any] {
        guard var resource = mutation["resource"] as? [String: Any],
            let env = resource["env"] as? [String: String]
        else {
            throw Abort(.internalServerError, reason: "The cached sandbox response is unsupported")
        }
        resource["env"] = env.mapValues { _ in "" }
        resource["envValuesHidden"] = !env.isEmpty
        var result = mutation
        result["resource"] = resource
        return result
    }
}
