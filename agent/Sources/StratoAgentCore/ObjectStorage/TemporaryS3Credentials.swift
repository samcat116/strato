import Foundation
import Logging
import StratoShared

/// S3 credentials that end by themselves.
public struct TemporaryS3Credentials: Codable, Equatable, Sendable, CustomStringConvertible {
    public let accessKey: String
    public let secretKey: String
    public let sessionToken: String
    public let expiresAt: Date

    public init(accessKey: String, secretKey: String, sessionToken: String, expiresAt: Date) {
        self.accessKey = accessKey
        self.secretKey = secretKey
        self.sessionToken = sessionToken
        self.expiresAt = expiresAt
    }

    /// Without the secrets, because descriptions end up in logs.
    public var description: String { "TemporaryS3Credentials(\(accessKey))" }

    /// Reads the answer of the Security Token Service.
    init?(_ body: Data) {
        let response = ObjectGatewayHTTPResponse(status: 200, body: body)
        func value(_ element: String) -> String? {
            let values = ObjectGatewayClient.values(of: element, in: response)
            return values.count == 1 && !values[0].isEmpty ? values[0] : nil
        }
        guard let accessKey = value("AccessKeyId"), let secretKey = value("SecretAccessKey"),
            let sessionToken = value("SessionToken"),
            // The gateway gives nanoseconds, which the parser doesn't know.
            let end = value("Expiration")?.split(separator: ".").first.map({ $0.hasSuffix("Z") ? $0 : $0 + "Z" }),
            let expiresAt = try? Date(String(end), strategy: .iso8601)
        else { return nil }
        self.init(accessKey: accessKey, secretKey: secretKey, sessionToken: sessionToken, expiresAt: expiresAt)
    }

    /// Trades a VM's identity token for credentials of its role (#1682).
    static func exchange(
        _ token: String, for access: InstanceBucketAccess, session: String, over transport: any ObjectGatewayTransport
    ) async throws -> TemporaryS3Credentials {
        let form = [
            "Action": "AssumeRoleWithWebIdentity", "Version": "2011-06-15", "RoleArn": access.roleArn,
            "RoleSessionName": session, "WebIdentityToken": token, "DurationSeconds": "3600",
        ]
        let response = try await transport.send(
            ObjectGatewayHTTPRequest(
                method: "POST", url: access.endpoint + "/",
                headers: ["content-type": "application/x-www-form-urlencoded"],
                body: Data(AWSRequestSignature.queryString(form).utf8)))
        guard response.status == 200 else {
            let code = ObjectGatewayClient.errorCode(response)
            // The gateway says no more than this, whatever it has against the token.
            if code == "AccessDenied", let claims = TokenClaims(token) {
                guard claims.algorithm.hasPrefix("RS") else {
                    throw ObjectGatewayError.tokenWithoutRSA(claims.algorithm)
                }
                throw ObjectGatewayError.tokenRefused(issuer: claims.issuer)
            }
            throw ObjectGatewayError.refused(
                operation: "give a VM temporary credentials", status: response.status, code: code)
        }
        guard let credentials = TemporaryS3Credentials(response.body) else {
            throw ObjectGatewayError.unexpectedAnswer("give a VM temporary credentials")
        }
        return credentials
    }
}

/// What an identity token says about how to check it. Only for explanations: the
/// signature isn't checked here.
private struct TokenClaims {
    let algorithm: String
    let issuer: String

    init?(_ token: String) {
        let parts = token.split(separator: ".").prefix(2).map { part -> [String: Any]? in
            var text = part.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            text += String(repeating: "=", count: (4 - text.count % 4) % 4)
            return Data(base64Encoded: text).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
        }
        guard parts.count == 2, let algorithm = parts[0]?["alg"] as? String, let issuer = parts[1]?["iss"] as? String
        else { return nil }
        self.algorithm = algorithm
        self.issuer = issuer
    }
}

/// The temporary S3 credentials of the VMs on this host.
///
/// They are fetched before a guest asks: S3 clients give the metadata service a
/// second to answer, and most ask only once.
public actor BucketCredentials {
    /// How long before their end credentials are replaced. S3 clients want new
    /// ones 15 minutes before it, and the gateway gives them for an hour.
    static let margin: TimeInterval = 30 * 60
    static let interval: Duration = .seconds(60)
    /// A guest that keeps asking doesn't make the host ask the gateway each time.
    static let pause: TimeInterval = 5
    static let maxAtOnce = 8
    /// Credentials that still work for longer than this hide a problem with
    /// getting the next ones, which the next sweeps may solve.
    static let warning: TimeInterval = 15 * 60

    /// Gets a VM's identity token for `InstanceBucketAccess.audience`.
    public typealias TokenSource = @Sendable (_ vmID: UUID) async throws -> String
    typealias TransportFactory = @Sendable (InstanceBucketAccess) throws -> any ObjectGatewayTransport

    private let token: TokenSource
    private let makeTransport: TransportFactory
    private let now: @Sendable () -> Date
    /// Off in tests that do every sweep themselves.
    private let sweepsByItself: Bool
    private let logger: Logger

    private var wanted: [UUID: InstanceBucketAccess] = [:]
    private var known: [UUID: TemporaryS3Credentials] = [:]
    private var failures: [UUID: (error: any Error, at: Date)] = [:]
    private var fetches: [UUID: (id: UUID, task: Task<TemporaryS3Credentials, any Error>)] = [:]
    private var renewal: Task<Void, Never>?

    public init(logger: Logger, token: @escaping TokenSource) {
        self.init(
            token: token, makeTransport: { try HTTPObjectGatewayTransport(caCertificates: $0.optionalCaCertificates) },
            now: { Date() }, logger: logger)
    }

    init(
        token: @escaping TokenSource, makeTransport: @escaping TransportFactory,
        now: @escaping @Sendable () -> Date, sweepsByItself: Bool = true, logger: Logger
    ) {
        self.token = token
        self.makeTransport = makeTransport
        self.now = now
        self.sweepsByItself = sweepsByItself
        self.logger = logger
    }

    /// Says which VMs of this host have a role now. Credentials of all others are
    /// forgotten.
    public func update(_ access: [UUID: InstanceBucketAccess]) {
        for (id, old) in wanted where access[id] != old {
            known[id] = nil
            failures[id] = nil
            fetches.removeValue(forKey: id)?.task.cancel()
        }
        wanted = access
        guard !access.isEmpty else {
            renewal?.cancel()
            renewal = nil
            return
        }
        guard sweepsByItself else { return }
        if renewal == nil {
            renewal = Task { [weak self] in
                while !Task.isCancelled {
                    await self?.renew()
                    try? await Task.sleep(for: Self.interval)
                }
            }
        } else if access.keys.contains(where: { known[$0] == nil && failures[$0] == nil }) {
            Task { await self.renew() }
        }
    }

    public func stop() { update([:]) }

    /// Credentials that work for some time yet.
    public func credentials(for id: UUID) async throws -> TemporaryS3Credentials {
        guard wanted[id] != nil else { throw GuestIdentityMintingError.unavailable }
        if let current = known[id], current.expiresAt > now().addingTimeInterval(60) { return current }
        if let last = failures[id], now() < last.at.addingTimeInterval(Self.pause) { throw last.error }
        return try await fetch(id)
    }

    /// Why VMs have no credentials, or soon won't (#2249).
    public func problems() -> [UUID: String] {
        let soon = now().addingTimeInterval(Self.warning)
        return failures.filter { id, _ in (known[id]?.expiresAt ?? .distantPast) <= soon }
            .mapValues { String(Self.reason($0.error).prefix(500)) }
    }

    private static func reason(_ error: any Error) -> String {
        (error as? any LocalizedError)?.errorDescription ?? "\(error)"
    }

    func renew() async {
        let end = now().addingTimeInterval(Self.margin)
        var due = wanted.keys.filter { (known[$0]?.expiresAt ?? .distantPast) <= end }[...]
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<Self.maxAtOnce {
                guard let id = due.popFirst() else { break }
                group.addTask { _ = try? await self.fetch(id, renewing: true) }
            }
            while await group.next() != nil {
                guard let id = due.popFirst(), !Task.isCancelled else { continue }
                group.addTask { _ = try? await self.fetch(id, renewing: true) }
            }
        }
    }

    /// Requests that arrive meanwhile share one exchange.
    private func fetch(_ id: UUID, renewing: Bool = false) async throws -> TemporaryS3Credentials {
        // A request from the VM or another sweep can finish while this VM
        // waits for a worker. Check again on the actor before starting work.
        if renewing, let current = known[id], current.expiresAt > now().addingTimeInterval(Self.margin) {
            return current
        }
        if let running = fetches[id] { return try await running.task.value }
        guard let access = wanted[id] else { throw GuestIdentityMintingError.unavailable }
        let task = Task { [token, makeTransport] in
            let token = try await token(id)
            let transport = try makeTransport(access)
            let result: Result<TemporaryS3Credentials, any Error>
            do {
                result = .success(
                    try await .exchange(
                        token, for: access, session: "vm-\(id.uuidString.lowercased())", over: transport))
            } catch {
                result = .failure(error)
            }
            await transport.close()
            return try result.get()
        }
        let fetchID = UUID()
        fetches[id] = (fetchID, task)
        let result = await task.result
        // The VM may have lost its role meanwhile, or have another one.
        guard fetches[id]?.id == fetchID else { throw GuestIdentityMintingError.unavailable }
        fetches[id] = nil
        switch result {
        case .success(let credentials):
            known[id] = credentials
            failures[id] = nil
            return credentials
        case .failure(let error):
            if failures.updateValue((error, now()), forKey: id) == nil {
                logger.warning(
                    "Could not get a VM's temporary S3 credentials",
                    metadata: ["strato.vm.id": .string(id.uuidString), "error": .string("\(error)")])
            }
            throw error
        }
    }
}
