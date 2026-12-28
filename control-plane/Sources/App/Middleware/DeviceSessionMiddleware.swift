import Crypto
import Foundation
import StratoShared
import Vapor

/// The long-lived cookie locates the session. Once enrolled, only a short-lived
/// companion authorizes normal requests. Both die with the same session record.
struct DeviceSessionMiddleware: AsyncMiddleware {
    static let cookie = "__Host-strato-dbsc"
    static let lifetime = 600
    private static let identifier = "dbsc_id"
    private static let publicKey = "dbsc_key"
    private static let grant = "dbsc_grant"
    private static let nonce = "dbsc_nonce"
    private static let deadline = "dbsc_deadline"
    private static let proofHeader = "Secure-Session-Response"
    private static let idHeader = "Sec-Secure-Session-Id"

    struct InteractiveLogin: StorageKey {
        typealias Value = Bool
    }

    struct LocalLogout: StorageKey {
        typealias Value = Bool
    }

    private static func random() -> String {
        Base64URL.encode([UInt8].random(count: 32))
    }

    private static func challenge(_ session: Session) -> String {
        let value = random()
        session.data[nonce] = value
        session.data[deadline] = String(Date().addingTimeInterval(300).timeIntervalSince1970)
        return value
    }

    private static func enrolled(_ session: Session) -> Bool {
        session.data[identifier] != nil || session.data[publicKey] != nil || session.data[grant] != nil
    }

    // Chrome can renew proactively while requests carrying the current
    // cookie are still in flight. Each grant remains valid until its own
    // deadline, with a MAC key unique to this enrollment.
    static func validGrant(_ cookie: String, key: String, now: Date = Date()) -> Bool {
        let parts = cookie.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, let expires = Int64(parts[1]), Double(expires) > now.timeIntervalSince1970,
            let mac = Base64URL.decode(String(parts[2]))
        else { return false }
        return HMAC<SHA256>.isValidAuthenticationCode(
            mac, authenticating: Data(parts.prefix(2).joined(separator: ".").utf8),
            using: SymmetricKey(data: Data(key.utf8)))
    }

    private static func authorized(_ request: Request) -> Bool {
        let data = request.session.data
        guard data[identifier] != nil, data[publicKey] != nil, let key = data[grant],
            let cookie = request.cookies[Self.cookie]?.string
        else { return false }
        return validGrant(cookie, key: key)
    }

    func respond(to request: Request, chainingTo next: AsyncResponder) async throws -> Response {
        let enrolled = request.hasSession && Self.enrolled(request.session)
        // An enrolled session and a bearer must never compete for the
        // request's identity. Leave the browser session intact on rejection.
        if enrolled, request.headers.bearerAuthorization != nil {
            throw Abort(.unauthorized, reason: "Send the bearer credential separately from the browser session.")
        }
        guard request.credential == nil, !request.isWorkloadAuthenticated else {
            return try await next.respond(to: request)
        }
        let https = request.controlPlaneConfiguration.bool(.httpTLSEnabled)
        let refresh = request.method == .POST && request.url.path == "/auth/dbsc/refresh"
        let logout = request.method == .POST && request.url.path == "/auth/logout"
        if enrolled, !refresh, !https || !Self.authorized(request) {
            if logout {
                // The normal handler destroys the session and records logout.
                // Without device proof it must not return an OIDC token hint.
                request.storage[LocalLogout.self] = true
            } else if request.method == .GET, request.url.path == "/auth/session" {
                request.auth.logout(User.self)
                request.session.destroy()
                return Response(status: .unauthorized)
            } else {
                // An in-flight request during enrollment can lack the new cookie.
                throw Abort(.unauthorized)
            }
        }

        let response = try await next.respond(to: request)
        if https, request.storage[InteractiveLogin.self] == true,
            (200..<400).contains(response.status.code), request.auth.has(User.self),
            !Self.enrolled(request.session)
        {
            let challenge = Self.challenge(request.session)
            response.headers.replaceOrAdd(
                name: "Secure-Session-Registration",
                value: "(ES256 RS256);path=\"/auth/dbsc/start\";challenge=\"\(challenge)\"")
            response.headers.replaceOrAdd(name: .cacheControl, value: "no-store")
        }
        if logout, enrolled || request.cookies[Self.cookie] != nil {
            response.cookies[Self.cookie] = .init(string: "", maxAge: 0, isSecure: true, isHTTPOnly: true)
        }
        return response
    }

    private static func browserSession(_ request: Request) throws -> Session {
        guard request.controlPlaneConfiguration.bool(.httpTLSEnabled),
            request.credential == nil, !request.isWorkloadAuthenticated, request.hasSession,
            let user = request.auth.get(User.self), let id = user.id,
            request.session.authenticated(User.self) == id
        else { throw Abort(.unauthorized) }
        return request.session
    }

    static func start(_ request: Request) async throws -> Response {
        let session = try browserSession(request)
        guard !enrolled(session) else { throw Abort(.unauthorized) }
        let key = try await verify(request, session: session, registered: nil)
        let id = random()
        session.data[identifier] = id
        session.data[grant] = random()
        session.data[publicKey] = String(decoding: try JSONEncoder().encode(key), as: UTF8.self)

        let response = Response()
        try response.content.encode(Configuration(sessionIdentifier: id), as: .json)
        try issueGrant(session, response: response)
        return response
    }

    static func refresh(_ request: Request) async throws -> Response {
        let session = try browserSession(request)
        guard let id = session.data[identifier], request.headers[idHeader] == [id], session.data[grant] != nil,
            let encoded = session.data[publicKey],
            let key = try? JSONDecoder().decode(DeviceSessionProof.PublicKey.self, from: Data(encoded.utf8))
        else { throw Abort(.unauthorized) }

        let response = Response()
        response.headers.replaceOrAdd(name: .cacheControl, value: "no-store")
        // Chrome may proactively sign the last cached challenge. Ask for a
        // fresh proof if that challenge was consumed or has since expired.
        if !request.headers.contains(name: proofHeader) || session.data[nonce] == nil
            || (session.data[deadline].flatMap(Double.init) ?? 0) <= Date().timeIntervalSince1970
        {
            response.status = .forbidden
            response.headers.replaceOrAdd(
                name: "Secure-Session-Challenge", value: "\"\(challenge(session))\";id=\"\(id)\"")
            return response
        }
        _ = try await verify(request, session: session, registered: key)
        try issueGrant(session, response: response)
        return response
    }

    private static func verify(
        _ request: Request, session: Session, registered: DeviceSessionProof.PublicKey?
    ) async throws -> DeviceSessionProof.PublicKey {
        guard let expected = session.data[nonce],
            let expires = session.data[deadline].flatMap(Double.init), expires > Date().timeIntervalSince1970,
            request.headers[proofHeader].count == 1, let token = request.headers.first(name: proofHeader)
        else { throw Abort(.unauthorized) }

        let key = try await DeviceSessionProof.verify(token, challenge: expected, registered: registered)
        // Valkey compares the original session bytes before committing this
        // change. Only one request can consume a challenge across replicas.
        session.data[nonce] = nil
        session.data[deadline] = nil
        return key
    }

    private static func issueGrant(_ session: Session, response: Response) throws {
        guard let key = session.data[grant] else { throw Abort(.unauthorized) }
        let expires = Int64(Date().timeIntervalSince1970) + Int64(lifetime)
        let payload = "\(random()).\(expires)"
        let mac = HMAC<SHA256>.authenticationCode(for: Data(payload.utf8), using: SymmetricKey(data: Data(key.utf8)))
        let value = "\(payload).\(Base64URL.encode(Array(mac)))"
        response.headers.replaceOrAdd(name: .cacheControl, value: "no-store")
        // Give Chrome time to renew before the server-side deadline, even
        // when the response takes a few seconds to reach the browser.
        response.cookies[cookie] = .init(
            string: value, maxAge: lifetime - 10, isSecure: true, isHTTPOnly: true, sameSite: .lax)
    }

    private struct Configuration: Encodable {
        let sessionIdentifier: String
        let refreshURL = "/auth/dbsc/refresh"
        let scope = ["include_site": false]
        let credentials = [
            ["type": "cookie", "name": cookie, "attributes": "Path=/; Secure; HttpOnly; SameSite=Lax"]
        ]

        enum CodingKeys: String, CodingKey {
            case sessionIdentifier = "session_identifier"
            case refreshURL = "refresh_url"
            case scope, credentials
        }
    }
}
