import Vapor

/// Refuses requests that other web pages make with a visitor's session cookie.
///
/// `SameSite=Lax` keeps the cookie from other sites, but sandbox previews may
/// be on Strato's own site, or even on another port of its host name, and what
/// runs there is not Strato (STR-318). So whatever changes something or opens a
/// WebSocket has to come from Strato's own pages. Programs, which send no
/// cookie or none of the headers looked at here, are not affected.
struct CrossOriginRequestMiddleware: AsyncMiddleware {
    /// Origins, besides the one the request was sent to, that are Strato.
    let trustedOrigins: Set<String>

    init(trustedOrigins: [String]) {
        self.trustedOrigins = Set(trustedOrigins.map(Self.normalized))
    }

    func respond(to request: Request, chainingTo next: any AsyncResponder) async throws -> Response {
        guard isAllowed(request) else {
            throw Abort(.forbidden, reason: "Requests from pages of another origin are refused")
        }
        return try await next.respond(to: request)
    }

    private func isAllowed(_ request: Request) -> Bool {
        let isUpgrade = request.headers.contains(name: .upgrade)
        guard ![.GET, .HEAD, .OPTIONS].contains(request.method) || isUpgrade,
            request.headers.first(name: .cookie) != nil, request.headers.first(name: .authorization) == nil
        else { return true }
        if let site = request.headers.first(name: "Sec-Fetch-Site"), site == "same-origin" || site == "none" {
            return true
        }
        guard let origin = request.headers.first(name: .origin).map(Self.normalized) else {
            // Old browsers and programs send neither header.
            return request.headers.first(name: "Sec-Fetch-Site") == nil
        }
        if trustedOrigins.contains(origin) { return true }
        // A proxy may have dropped the port from `Host`, and a preview can be
        // on another port of the same name.
        if request.application.sandboxPreviews?.address.serves(origin: origin) == true { return false }
        guard let host = request.headers.first(name: .host)?.lowercased() else { return false }
        return origin == "https://\(host)" || origin == "http://\(host)"
    }

    private static func normalized(_ origin: String) -> String {
        let origin = origin.lowercased()
        return origin.hasSuffix("/") ? String(origin.dropLast()) : origin
    }
}
