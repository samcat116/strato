import Foundation
import NIOHTTP1
import Vapor

/// What the preview listener changes in requests and responses.
///
/// The server in the sandbox sees what it would see if a browser on the same
/// machine had asked `localhost`. Development servers are configured for that:
/// many refuse other host names. Nothing that identifies the user to Strato
/// reaches it.
struct SandboxPreviewRewriting: Sendable {
    static let tokenHeader = "X-Strato-Preview-Token"

    let target: SandboxPreviewTarget
    /// The origin the browser sees.
    let origin: String

    private var localOrigin: String { "http://localhost:\(target.port)" }

    // MARK: - Cookies

    /// `__Host-` cookies are bound to one host name and cannot be set by its
    /// siblings, but browsers take them only over HTTPS.
    static func cookieName(isSecure: Bool) -> String { isSecure ? "__Host-strato-preview" : "strato-preview" }

    /// Cookies ignore ports, so a preview on Strato's own host name is sent
    /// Strato's session cookie too.
    private static let privateCookies: Set<String> = [
        Application.sessionCookieName(isSecure: true), Application.sessionCookieName(isSecure: false),
        DeviceSessionMiddleware.cookie, cookieName(isSecure: true), cookieName(isSecure: false),
    ]

    static func cookies(in headers: HTTPHeaders) -> [(name: String, value: String)] {
        headers["cookie"].flatMap { $0.split(separator: ";") }.map { pair in
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            return (parts[0], parts.count > 1 ? parts[1] : "")
        }
    }

    // MARK: - Requests

    func request(_ head: HTTPMessageHead) -> HTTPMessageHead {
        var head = head
        let isUpgrade = head.isUpgradeRequest
        let cookies = Self.cookies(in: head.headers).filter { !Self.privateCookies.contains($0.name) }
        var headers = HTTPHeaders()
        for (name, value) in head.headers {
            switch name.lowercased() {
            case "host": headers.add(name: name, value: "localhost:\(target.port)")
            case "origin": headers.add(name: name, value: value == origin ? localOrigin : value)
            case "cookie", "connection", "keep-alive", "proxy-connection", "proxy-authorization", "forwarded",
                "x-real-ip", Self.tokenHeader.lowercased():
                continue
            // Tailscale Serve adds the visitor's name and address.
            case let name where name.hasPrefix("x-forwarded-") || name.hasPrefix("tailscale-"): continue
            default: headers.add(name: name, value: value)
            }
        }
        if !cookies.isEmpty {
            headers.add(name: "Cookie", value: cookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; "))
        }
        // One request per connection, so what ends the response is always clear.
        headers.add(name: "Connection", value: isUpgrade ? "Upgrade" : "close")
        head.headers = headers
        return head
    }

    // MARK: - Responses

    func response(_ head: HTTPMessageHead) -> HTTPMessageHead {
        var head = head
        var headers = HTTPHeaders()
        for (name, value) in head.headers {
            switch name.lowercased() {
            case "location": headers.add(name: name, value: publicLocation(value))
            case "set-cookie":
                let cookie = value.prefix { $0 != "=" && $0 != ";" }.trimmingCharacters(in: .whitespaces)
                if !Self.privateCookies.contains(cookie) { headers.add(name: name, value: value) }
            // The last two would act on Strato itself when it shares the host
            // name or the site.
            case "connection", "keep-alive", "proxy-connection", "strict-transport-security", "clear-site-data":
                continue
            default: headers.add(name: name, value: value)
            }
        }
        headers.add(name: "Connection", value: head.status == 101 ? "Upgrade" : "close")
        head.headers = headers
        return head
    }

    /// Turns a redirect to the server's own idea of its address into one that
    /// the browser can follow.
    private func publicLocation(_ location: String) -> String {
        guard let url = URLComponents(string: location), let host = url.host?.lowercased(),
            ["localhost", "127.0.0.1", "0.0.0.0", "[::1]"].contains(host),
            let defaultPort = ["http": 80, "https": 443][url.scheme?.lowercased()],
            url.port ?? defaultPort == Int(target.port), let end = location.range(of: "://")?.upperBound
        else { return location }
        return origin + location[end...].drop { $0 != "/" && $0 != "?" && $0 != "#" }
    }
}

extension HTTPMessageHead {
    var isUpgradeRequest: Bool {
        headers.contains(name: "upgrade")
            && headers[canonicalForm: "connection"].contains { $0.lowercased() == "upgrade" }
    }

    /// The status, when this is the head of a response.
    var status: Int? {
        let parts = startLine.split(separator: " ", maxSplits: 2)
        guard parts.count >= 2, parts[0].hasPrefix("HTTP/1."), parts[1].count == 3 else { return nil }
        return Int(parts[1])
    }

    /// The method and target, when this is the head of a request.
    var request: (method: String, target: String)? {
        let parts = startLine.split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 3, !parts[0].isEmpty, parts[1].hasPrefix("/"),
            parts[2] == "HTTP/1.1" || parts[2] == "HTTP/1.0"
        else { return nil }
        return (String(parts[0]), String(parts[1]))
    }
}
