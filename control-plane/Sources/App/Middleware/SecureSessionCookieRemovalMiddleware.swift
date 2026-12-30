import Vapor

/// Vapor removes the cookie of an ended session without `Secure`, whatever the
/// cookie factory says. Browsers ignore a `__Host-` cookie that lacks it, so the
/// dead session ID would stay in the browser.
///
/// Must be registered before the sessions middleware, whose response it corrects.
struct SecureSessionCookieRemovalMiddleware: AsyncMiddleware {
    let cookieName: String

    func respond(to request: Request, chainingTo next: any AsyncResponder) async throws -> Response {
        let response = try await next.respond(to: request)
        if var cookie = response.cookies[cookieName], cookie.string.isEmpty {
            cookie.isSecure = true
            cookie.isHTTPOnly = true
            response.cookies[cookieName] = cookie
        }
        return response
    }
}
