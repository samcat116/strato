import Foundation
import NIOHTTP1

/// What the listener answers itself: a small page for people, a line of text
/// for programs.
struct SandboxPreviewPage: Sendable {
    let status: HTTPResponseStatus
    let title: String
    let message: String
    var link: (title: String, url: String)?
    /// Load the page again after this many seconds.
    var refresh: Int?

    func response(to request: HTTPMessageHead?) -> HTTPMessageHead.WithBody {
        let wantsHTML = request?.headers["accept"].contains { $0.contains("text/html") } ?? false
        let body = wantsHTML ? html : "\(title). \(message)\n"
        var headers: HTTPHeaders = [
            "Content-Type": wantsHTML ? "text/html; charset=utf-8" : "text/plain; charset=utf-8",
            "Content-Length": String(body.utf8.count),
            "Cache-Control": "no-store",
            "Content-Security-Policy": "default-src 'none'; style-src 'unsafe-inline'; frame-ancestors 'none'",
            "Connection": "close",
        ]
        if wantsHTML, let refresh { headers.add(name: "Refresh", value: String(refresh)) }
        return .init(
            head: HTTPMessageHead(startLine: "HTTP/1.1 \(status.code) \(status.reasonPhrase)", headers: headers),
            body: request?.request?.method == "HEAD" ? "" : body)
    }

    private var html: String {
        let action = link.map { "<p><a href=\"\(Self.escape($0.url))\">\(Self.escape($0.title))</a></p>" } ?? ""
        return """
            <!DOCTYPE html>
            <html lang="en"><head><meta charset="utf-8"><title>\(Self.escape(title))</title>
            <meta name="viewport" content="width=device-width, initial-scale=1">
            <style>
            :root { color-scheme: light dark; }
            body { font: 16px/1.5 system-ui, sans-serif; margin: 0; min-height: 100vh; }
            body { display: grid; place-content: center; }
            main { max-width: 32rem; padding: 2rem; }
            h1 { font-size: 1.25rem; margin: 0 0 .5rem; }
            p { margin: 0 0 1rem; opacity: .8; }
            </style></head>
            <body><main><h1>\(Self.escape(title))</h1><p>\(Self.escape(message))</p>\(action)</main></body></html>

            """
    }

    private static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }
}

extension HTTPMessageHead {
    struct WithBody: Sendable {
        let head: HTTPMessageHead
        var body = ""
    }

    static func redirect(
        _ status: HTTPResponseStatus, to location: String, adding extra: HTTPHeaders = [:]
    ) -> WithBody {
        var headers: HTTPHeaders = [
            "Location": location, "Content-Length": "0", "Cache-Control": "no-store", "Connection": "close",
        ]
        headers.add(contentsOf: extra)
        return .init(
            head: HTTPMessageHead(startLine: "HTTP/1.1 \(status.code) \(status.reasonPhrase)", headers: headers))
    }
}
