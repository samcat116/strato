import Fluent
import Foundation
import Vapor

/// Who made a request, and with which sign-in, kept for as long as something
/// the request opened stays open.
///
/// `req.can` answers for the moment of the request, and remembers its answer.
/// A shell, a console or a connection to a sandbox port can outlive that by
/// hours, so it asks here instead, from the database each time (#1949).
struct RequestSignIn: Hashable, Sendable {
    enum Source: Codable, Hashable, Sendable {
        case session(id: String)
        case apiKey(id: UUID)
        case cliSession(id: UUID)
        case serviceAccountToken(id: UUID)
        case workload(spiffeID: String)
    }

    let principalType: IAMPrincipalType
    let principalID: UUID
    /// For users: signing out everywhere ends what they opened too.
    let sessionEpoch: Int?
    let source: Source

    /// A browser's session storage could not confirm the credential. Unlike
    /// a coordination or authorization outage, this must fail closed.
    private struct SessionStoreUnavailable: Error {}

    /// Whether the sign-in still exists and may do `action`.
    func allows(_ action: String, on node: IAMNode, path: String, app: Application) async throws -> Bool {
        guard let principal = IAMPrincipal.requestPrincipal(type: principalType, id: principalID) else {
            return false
        }
        // One handle for the whole check. A query doesn't stop when shutdown
        // cancels it, and by the time it is back `app.db` may be gone.
        guard let db = app.liveDB else { throw CancellationError() }
        if principal.type == .user {
            guard let user = try await User.find(principal.id, on: db), user.disabledAt == nil,
                user.sessionEpoch == sessionEpoch
            else { return false }
        }
        try Task.checkCancellation()
        // What was opened can do no more than the credential that opened it.
        var restriction = CredentialRestriction.unrestricted
        var credential: CredentialReference?
        switch source {
        case .session(let id):
            // This is asked all the time, which must not keep an idle session
            // from expiring.
            let sessionID = SessionID(string: id)
            let data: SessionData?
            do {
                data = try await app.peekSession(sessionID)
            } catch {
                try Task.checkCancellation()
                throw SessionStoreUnavailable()
            }
            guard let data,
                Session(id: sessionID, data: data).authenticated(User.self) == principal.id
            else { return false }
        case .workload(let spiffeID):
            guard try await WorkloadRegistry.resolve(spiffeID: spiffeID, on: db)?.principal == principal else {
                return false
            }
        case .apiKey(let id):
            guard let key = try await APIKey.find(id, on: db), key.isValid else { return false }
            restriction = key.restriction
            credential = CredentialReference(kind: .apiKey, id: id)
        case .cliSession(let id):
            // The access token lasts an hour and is renewed; the login counts.
            guard let session = try await CLISession.find(id, on: db), !session.isRevoked,
                session.refreshTokenExpiresAt > Date()
            else { return false }
            restriction = session.restriction
            credential = CredentialReference(kind: .cliSession, id: id)
        case .serviceAccountToken(let id):
            guard let token = try await ServiceAccountAccessToken.find(id, on: db),
                token.expiresAt > Date(), token.$serviceAccount.id == principal.id
            else { return false }
        }
        try Task.checkCancellation()
        return try await IAMAuthorizer.authorize(
            principal: principal, action: action, node: node,
            context: IAMCheckContext(path: path, method: "GET", requestID: nil),
            state: IAMRequestAuthState(restriction: restriction, credential: credential),
            app: app, db: db
        ).allowed
    }

    /// How many checks in a row may fail to find out before the sign-in counts
    /// as gone. A short database or evaluator outage does not cut off an
    /// open connection. Session-store failures are different: fail closed
    /// at the first unsuccessful read.
    private static let toleratedFailures = 3

    /// Returns once the sign-in is gone, may no longer do `action`, or can't be
    /// confirmed for longer than a short outage.
    func lapse(of action: String, on node: IAMNode, path: String, app: Application) async throws {
        var failures = 0
        while failures <= Self.toleratedFailures {
            try await Task.sleep(for: app.openSessionCheckInterval)
            do {
                let allowed = try await allows(action, on: node, path: path, app: app)
                try Task.checkCancellation()
                guard allowed else { return }
                failures = 0
            } catch is SessionStoreUnavailable {
                try Task.checkCancellation()
                return
            } catch {
                try Task.checkCancellation()
                failures += 1
            }
        }
    }
}

extension Request {
    /// The sign-in behind this request, or `nil` if there is none that could be
    /// looked up again later.
    var signIn: RequestSignIn? {
        guard let principal = try? requireActingPrincipal(), let source = signInSource else { return nil }
        return RequestSignIn(
            principalType: principal.type, principalID: principal.id,
            sessionEpoch: principal.type == .user ? auth.get(User.self)?.sessionEpoch : nil, source: source)
    }

    private var signInSource: RequestSignIn.Source? {
        if let id = apiKey?.id { return .apiKey(id: id) }
        if let id = cliSession?.id { return .cliSession(id: id) }
        if let user = auth.get(User.self) {
            guard hasSession, session.authenticated(User.self) == user.id else { return nil }
            return session.id.map { .session(id: $0.string) }
        }
        if let id = serviceAccountToken?.id { return .serviceAccountToken(id: id) }
        return authenticatedWorkload.map { .workload(spiffeID: $0.spiffeID.uri) }
    }

    /// Runs `end` when whoever opened something with this request may no longer
    /// use it. Call the returned closure when it is closed.
    func watchAccess(
        _ action: String, on node: IAMNode, end: @escaping @Sendable () async -> Void
    ) -> @Sendable () -> Void {
        let signIn = signIn
        let path = url.path
        let app = application
        // Tracked, because the database goes away with the application.
        return app.backgroundTasks.watch {
            // A sign-in that can't be looked up can't be revoked: keep nothing
            // open on it.
            if let signIn {
                do { try await signIn.lapse(of: action, on: node, path: path, app: app) } catch { return }
            }
            await end()
        }
    }
}

extension Application {
    private struct OpenSessionCheckIntervalKey: StorageKey { typealias Value = Duration }

    /// How often open shells, consoles and port connections are checked.
    var openSessionCheckInterval: Duration {
        get { storage[OpenSessionCheckIntervalKey.self] ?? .seconds(15) }
        set { setStorageValue(OpenSessionCheckIntervalKey.self, to: newValue) }
    }
}
