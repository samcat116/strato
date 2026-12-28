import Logging
import StratoShared
import Vapor

/// Replaces Vapor's request-id with the canonical key for console and OTLP logs.
struct RequestLogMetadataMiddleware: AsyncMiddleware {
    func respond(
        to request: Request,
        chainingTo next: any AsyncResponder
    ) async throws -> Response {
        var logger = request.logger
        logger[metadataKey: LogMetadata.Key.requestID] = .string(request.id)
        logger[metadataKey: "request-id"] = nil
        request.logger = logger
        return try await withLogger(logger) { _ in
            try await next.respond(to: request)
        }
    }
}
