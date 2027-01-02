import Foundation

enum ObjectGatewayError: Error, Equatable, CustomStringConvertible, LocalizedError {
    case unreachable(String)
    case unknownAccessKey
    case wrongSecretKey
    case unknownKeys
    case clockSkew
    case missingCapabilities([String])
    case tooOld(String?)
    case unknownEndpointName(String)
    case notAGateway(String)
    case otherCluster(String)
    case foreignAccount(String)
    case providersRemain(String)
    case foreignUser(String)
    case foreignBucket(String)
    case otherObjectLock(String)
    case lostKey
    case keysFirst
    case noTemporaryCredentials
    case noIssuer
    case noServiceIdentity
    case tokenWithoutRSA(String)
    case tokenRefused(issuer: String)
    case holdsObjects
    case lockedObjects(Int)
    case unexpectedAnswer(String)
    case superseded
    case refused(operation: String, status: Int, code: String?)

    var description: String {
        switch self {
        case .unreachable(let reason): "The gateway can't be reached: \(reason)"
        case .unknownAccessKey: "The gateway doesn't know the administrator's access key"
        case .wrongSecretKey: "The administrator's secret key is wrong"
        case .unknownKeys: "The administrator's access key or secret key is wrong"
        case .clockSkew: "The clocks of the gateway and this host differ by more than 15 minutes"
        case .missingCapabilities(let missing):
            "The administrator lacks the capabilities \(missing.joined(separator: ", ")). Add them with "
                + "'radosgw-admin caps add --uid=<user> --caps=\"\(missing.joined(separator: ";"))\"'"
        case .tooOld(let release):
            "The gateway runs Ceph \(release.map { "'\($0)'" } ?? "of an older release"). Object storage needs 19.2 "
                + "(Squid) or later, which has accounts"
        case .unknownEndpointName(let host):
            "The gateway takes '\(host)' for the name of a bucket. Set 'rgw_dns_name' to it, or add it to the zone "
                + "group's hostnames"
        case .notAGateway(let url): "\(url) isn't a Ceph Object Gateway"
        case .otherCluster(let id):
            "The gateway belongs to another Ceph cluster, \(id), than the one with the projects' data"
        case .foreignAccount(let id): "The gateway already has an account \(id) that Strato didn't make"
        case .providersRemain(let id):
            "Account \(id) still has OIDC providers. Review their ownership before removing them on the gateway"
        case .foreignUser(let id): "The gateway already has a user \(id) that belongs to another account"
        case .foreignBucket(let name):
            "The gateway already has a bucket '\(name)' in this organization that Strato didn't make"
        case .otherObjectLock(let name): "The gateway already has a bucket '\(name)' with another object lock setting"
        case .lostKey:
            "The gateway no longer has this key, and Strato doesn't keep secrets. Revoke it and make another one"
        case .keysFirst:
            "The bucket waits until all of the project's access keys, and what its VMs may do, are up to date"
        case .noTemporaryCredentials:
            "The gateway gives out no temporary credentials, which VMs need. Set 'rgw_sts_key' to 16 characters of "
                + "your own and 'rgw_s3_auth_use_sts' to true, and restart it"
        case .noServiceIdentity: "The role needs an HTTPS issuer and 1 to 20 registered local SPIFFE identities"
        case .noIssuer: "This installation publishes no keys for identity tokens, so VMs can't use buckets"
        case .tokenWithoutRSA(let algorithm):
            "Strato signs identity tokens with a key for \(algorithm), and the gateway takes only RSA keys. Change the "
                + "installation to RSA keys, as the documentation of guest certificates says"
        case .tokenRefused(let issuer):
            "The gateway refused the VM's identity token. It has to reach \(issuer) and trust the certificate there"
        case .holdsObjects: "The bucket still holds objects"
        case .lockedObjects(let count):
            "Object lock still protects \(count) version\(count == 1 ? "" : "s") of objects in the bucket"
        case .unexpectedAnswer(let operation):
            "The gateway gave an answer that Strato doesn't understand when asked to \(operation)"
        case .superseded: "The control plane has other orders, or hasn't been heard from for a while"
        case .refused(let operation, let status, let code):
            "The gateway refused to \(operation): \(code ?? "HTTP \(status)")"
        }
    }

    var errorDescription: String? { description }
}

/// The parts of a Ceph Object Gateway's APIs that Strato uses.
struct ObjectGatewayClient: Sendable {
    /// What the administrator must be able to do.
    static let neededCapabilities = [
        Capability(type: "accounts", perm: "*"), Capability(type: "buckets", perm: "read"),
        Capability(type: "info", perm: "read"), Capability(type: "users", perm: "*"),
    ]
    /// The releases before accounts that still name themselves.
    private static let oldReleases: Set<String> = ["nautilus", "octopus", "pacific", "quincy", "reef"]

    let endpoint: String
    let adminEndpoint: String
    let administrator: S3Credentials
    let transport: any ObjectGatewayTransport
    var managesServiceRoles = false
    var now: @Sendable () -> Date = { Date() }
    /// Whether this agent may still change anything, asked before every change.
    var mayChange: @Sendable () async -> Bool = { true }

    /// Finds out whether everything is in place to manage the gateway, and
    /// returns the Ceph release that it says it is.
    func check() async throws -> String? {
        let user = try await admin("GET", "/user", ["access-key": administrator.accessKey])
        let release = Self.release(user.server)
        if let release, Self.oldReleases.contains(release) { throw ObjectGatewayError.tooOld(release) }
        guard user.status == 200 else {
            // Even looking at its own user takes a capability.
            guard user.status != 403 else {
                // One that gives out temporary credentials doesn't say that it doesn't
                // know a key. Anyone whom it knows may list their own buckets.
                let buckets = try await signed(
                    "GET", at: adminEndpoint, path: "/", query: [:], credentials: administrator)
                guard buckets.status != 403 else { throw ObjectGatewayError.unknownKeys }
                throw ObjectGatewayError.missingCapabilities(Self.neededCapabilities.map(\.description))
            }
            throw refusal(user, to: "show its administrator")
        }
        guard let info = try? JSONDecoder().decode(UserInfo.self, from: user.body) else {
            throw ObjectGatewayError.notAGateway(adminEndpoint)
        }
        let missing = Self.neededCapabilities.filter { needed in
            !(info.caps ?? []).contains { $0.type == needed.type && [needed.perm, "*"].contains($0.perm) }
        }
        guard missing.isEmpty else {
            throw ObjectGatewayError.missingCapabilities(missing.map(\.description))
        }

        // No account has this number, so "not found" is the good answer.
        let account = try await admin("GET", "/account", ["id": "RGW00000000000000000"])
        guard account.status == 200 || account.status == 404 else {
            if account.status == 405 { throw ObjectGatewayError.tooOld(release) }
            throw refusal(account, to: "look for an account")
        }
        try await checkEndpoint()
        return release
    }

    /// Without a signature, the gateway lists no buckets for its own name, and
    /// says that there is no such bucket for a name it doesn't know.
    private func checkEndpoint() async throws {
        let response = try await transport.send(
            ObjectGatewayHTTPRequest(method: "GET", url: endpoint + "/", headers: [:], body: Data()))
        let body = String(decoding: response.body, as: UTF8.self)
        if response.status == 404, body.contains("<Code>NoSuchBucket</Code>") {
            throw ObjectGatewayError.unknownEndpointName(URLComponents(string: endpoint)?.host ?? endpoint)
        }
        // A gateway may be set to refuse anonymous requests altogether.
        guard body.contains("<ListAllMyBucketsResult") || body.contains("<Code>AccessDenied</Code>") else {
            throw ObjectGatewayError.notAGateway(endpoint)
        }
    }

    // MARK: Requests

    /// Sends a request to the Admin Ops API. Answers that mean the
    /// administrator's key itself is no good become errors; others are for the
    /// caller to judge.
    func admin(
        _ method: String, _ path: String, _ query: [String: String] = [:]
    ) async throws -> ObjectGatewayHTTPResponse {
        if method != "GET", await !mayChange() { throw ObjectGatewayError.superseded }
        let response = try await signed(
            method, at: adminEndpoint, path: "/admin" + path, query: query.merging(["format": "json"]) { $1 },
            credentials: administrator)
        switch Self.errorCode(response) {
        case "InvalidAccessKeyId": throw ObjectGatewayError.unknownAccessKey
        case "SignatureDoesNotMatch": throw ObjectGatewayError.wrongSecretKey
        case "RequestTimeTooSkewed": throw ObjectGatewayError.clockSkew
        default: return response
        }
    }

    func signed(
        _ method: String, at base: String, path: String, query: [String: String], headers: [String: String] = [:],
        body: Data = Data(), credentials: S3Credentials, service: String = "s3"
    ) async throws -> ObjectGatewayHTTPResponse {
        guard let host = Self.hostHeader(base) else { throw ObjectGatewayError.notAGateway(base) }
        let headers = AWSRequestSignature(credentials: credentials, service: service).headers(
            method: method, host: host, path: path, query: query, headers: headers, body: body, at: now())
        let url =
            base + AWSRequestSignature.encode(path, keepingSlashes: true) + "?"
            + AWSRequestSignature.queryString(query)
        return try await transport.send(
            ObjectGatewayHTTPRequest(method: method, url: url, headers: headers, body: body))
    }

    func refusal(_ response: ObjectGatewayHTTPResponse, to operation: String) -> ObjectGatewayError {
        guard let code = Self.errorCode(response) else {
            return Self.release(response.server) == nil
                ? .notAGateway(adminEndpoint) : .refused(operation: operation, status: response.status, code: nil)
        }
        return .refused(operation: operation, status: response.status, code: code)
    }

    /// The host and port as the HTTP client sends them: without the port when it
    /// is the scheme's own.
    static func hostHeader(_ url: String) -> String? {
        guard let parts = URLComponents(string: url), let host = parts.host, !host.isEmpty else { return nil }
        let standard = parts.scheme == "https" ? 443 : 80
        guard let port = parts.port, port != standard else { return host }
        return "\(host):\(port)"
    }

    /// `tentacle` from `Ceph Object Gateway (tentacle)`.
    static func release(_ server: String?) -> String? {
        guard let server, server.hasPrefix("Ceph Object Gateway ("), server.hasSuffix(")") else { return nil }
        let name = server.dropFirst("Ceph Object Gateway (".count).dropLast()
        guard !name.isEmpty, name.count <= 32, name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else {
            return nil
        }
        return name.lowercased()
    }

    /// The gateway's name for what went wrong. The Admin Ops API answers in JSON
    /// and the S3 API in XML.
    static func errorCode(_ response: ObjectGatewayHTTPResponse) -> String? {
        guard response.status >= 400 else { return nil }
        struct Failure: Decodable { let Code: String }
        if let failure = try? JSONDecoder().decode(Failure.self, from: response.body) { return failure.Code }
        let text = String(decoding: response.body.prefix(4096), as: UTF8.self)
        guard let start = text.range(of: "<Code>"),
            let end = text.range(of: "</Code>", range: start.upperBound..<text.endIndex)
        else { return nil }
        return String(text[start.upperBound..<end.lowerBound].prefix(64))
    }

    struct Capability: Decodable, CustomStringConvertible {
        let type: String
        let perm: String

        var description: String { "\(type)=\(perm)" }
    }

    private struct UserInfo: Decodable { let caps: [Capability]? }
}
