import Vapor

/// Marks the endpoints that policies replaced (#2009).
///
/// They work for one more release. Each reads and writes policies that are one
/// role for one principal in one place, and refuses to change any other. The
/// headers are the ones of RFC 9745.
struct DeprecatedEndpointMiddleware: AsyncMiddleware {
    /// 2026-12-29, when `/api/policies` took over.
    private static let since = "@1798502400"

    func respond(to request: Request, chainingTo next: any AsyncResponder) async throws -> Response {
        let response = try await next.respond(to: request)
        Self.mark(response)
        return response
    }

    /// For an endpoint where only one field is deprecated.
    static func mark(_ response: Response) {
        response.headers.replaceOrAdd(name: "Deprecation", value: since)
        response.headers.add(name: .link, value: "</api/policies>; rel=\"successor-version\"")
    }
}
