import Vapor

/// Refuses requests that other web pages make with a visitor's session cookie.
///
/// `SameSite=Lax` keeps the cookie from other sites, but sandbox previews may
/// be on Strato's own site, under the same domain, and what runs there is not
/// Strato (STR-318). So whatever changes something or opens a
/// WebSocket has to come from Strato's own pages. Programs, which send no
/// cookie or none of the headers looked at here, are not affected.
struct CrossOriginRequestMiddleware: AsyncMiddleware {
    /// Origins, besides the one the request was sent to, that are Strato.
    let trustedOrigins: Set<String>

    init(configuration: ControlPlaneConfiguration) {
        trustedOrigins = Self.trustedOrigins(configuration)
    }

    static func trustedOrigins(_ configuration: ControlPlaneConfiguration) -> Set<String> {
        Set(
            [ControlPlaneStringKey.webauthnRelyingPartyOrigin, .baseURL, .stratoPublicURL]
                .compactMap(configuration.string).map(normalized))
    }

    func respond(to request: Request, chainingTo next: any AsyncResponder) async throws -> Response {
        if ![.GET, .HEAD, .OPTIONS].contains(request.method) || request.headers.contains(name: .upgrade) {
            try requireOwnPage(request)
        }
        return try await next.respond(to: request)
    }

    /// For handlers of a `GET` that changes something after all.
    func requireOwnPage(_ request: Request) throws {
        guard isAllowed(request) else {
            throw Abort(.forbidden, reason: "Requests from pages of another origin are refused")
        }
    }

    private func isAllowed(_ request: Request) -> Bool {
        // Browsers add Basic credentials by themselves, for example for a proxy
        // in front of Strato. A token only comes from a program.
        guard request.headers.first(name: .cookie) != nil, !request.headers.presentsToken
        else { return true }
        if let site = request.headers.first(name: "Sec-Fetch-Site"), site == "same-origin" || site == "none" {
            return true
        }
        guard let origin = request.headers.first(name: .origin).map(Self.normalized) else {
            // Old browsers and programs send neither header.
            return request.headers.first(name: "Sec-Fetch-Site") == nil
        }
        if trustedOrigins.contains(origin) { return true }
        guard let host = request.headers.first(name: .host)?.lowercased() else { return false }
        return origin == "https://\(host)" || origin == "http://\(host)"
    }

    private static func normalized(_ origin: String) -> String {
        let origin = origin.lowercased()
        return origin.hasSuffix("/") ? String(origin.dropLast()) : origin
    }
}
