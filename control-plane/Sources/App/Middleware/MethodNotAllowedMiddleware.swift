import RoutingKit
import Vapor

/// Answers a method that a path doesn't have with 405 and the methods it does
/// have, instead of the router's 404 (RFC 9110 section 15.5.6).
///
/// Runs last, so only a request that got through authentication reaches it. It
/// looks at the routes only after no route matched, which is rare enough to go
/// through all of them.
struct MethodNotAllowedMiddleware: AsyncMiddleware {
    func respond(to request: Request, chainingTo next: any AsyncResponder) async throws -> Response {
        do {
            return try await next.respond(to: request)
        } catch let error as any AbortError where error.status == .notFound && request.route == nil {
            let path = request.url.path.split(separator: "/").map(String.init)
            var methods = Set(
                request.application.routes.all.filter { Self.matches($0.path, path) }.map(\.method.rawValue))
            guard !methods.isEmpty else { throw error }
            if methods.contains("GET") { methods.insert("HEAD") }
            throw Abort(
                .methodNotAllowed, headers: ["Allow": methods.sorted().joined(separator: ", ")],
                reason: "This path doesn't have the method \(request.method.rawValue)")
        }
    }

    static func matches(_ route: [RoutingKit.PathComponent], _ path: [String]) -> Bool {
        for (index, component) in route.enumerated() {
            if case .catchall = component { return index < path.count }
            guard index < path.count else { return false }
            if case .constant(let constant) = component, constant != path[index] { return false }
        }
        return route.count == path.count
    }
}
