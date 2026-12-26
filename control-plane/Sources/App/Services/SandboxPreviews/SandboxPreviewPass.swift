import Crypto
import Fluent
import Foundation
import Vapor

/// What a browser holds to see a preview: the port it is for and who asked for
/// it. Only Strato can make or read one, and it is checked again on every
/// request, so it stops working when its holder loses access.
struct SandboxPreviewPass: Codable, Equatable, Sendable {
    enum Kind: String, Codable {
        /// In an address, to be exchanged for a cookie at once.
        case ticket
        /// In the cookie or the header that comes with every request.
        case access
    }

    /// The sign-in that asked for the preview, which ends with it.
    enum Source: Codable, Hashable {
        case session(id: String)
        case apiKey(id: UUID)
        case cliSession(id: UUID)
        case workload(spiffeID: String)
    }

    static let ticketLifetime: TimeInterval = 60
    static let accessLifetime: TimeInterval = 12 * 60 * 60

    var kind: Kind
    let target: SandboxPreviewTarget
    let principalType: IAMPrincipalType
    let principalID: UUID
    /// For users: signing out everywhere ends their previews too.
    let sessionEpoch: Int?
    let source: Source
    /// When the access token that asked runs out, if it does so by itself.
    var credentialExpiresAt: Date?
    /// Where a ticket leads.
    var path: String?
    /// Set by ``issued(as:path:now:)``; until then the pass opens nothing.
    var expiresAt = Date.distantPast

    /// The same pass as something else, valid from now on.
    func issued(as kind: Kind, path: String? = nil, now: Date = Date()) -> SandboxPreviewPass {
        var pass = self
        pass.kind = kind
        pass.path = path
        let expiresAt = now.addingTimeInterval(kind == .ticket ? Self.ticketLifetime : Self.accessLifetime)
        pass.expiresAt = min(expiresAt, credentialExpiresAt ?? expiresAt)
        return pass
    }
}

extension Request {
    /// The sign-in behind this request, as far as a preview can depend on it.
    var sandboxPreviewSource: SandboxPreviewPass.Source? {
        if let id = apiKey?.id { return .apiKey(id: id) }
        if let id = cliSession?.id { return .cliSession(id: id) }
        if let user = auth.get(User.self) {
            guard hasSession, session.authenticated(User.self) == user.id else { return nil }
            return session.id.map { .session(id: $0.string) }
        }
        return authenticatedWorkload.map { .workload(spiffeID: $0.spiffeID.uri) }
    }
}

/// Turns passes into tokens and back. Tokens are encrypted, because a pass can
/// name the browser session it came from, which is as good as a password.
struct SandboxPreviewSealer: Sendable {
    let key: SymmetricKey

    func seal(_ pass: SandboxPreviewPass) throws -> String {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        guard let sealed = try AES.GCM.seal(encoder.encode(pass), using: key).combined else {
            throw CryptoKitError.incorrectParameterSize
        }
        return Self.base64URL(sealed)
    }

    /// The pass in `token`, unless it is forged, of another kind or expired.
    func open(_ token: String, as kind: SandboxPreviewPass.Kind, now: Date = Date()) -> SandboxPreviewPass? {
        // One pass has one spelling, or a used ticket could be spelled anew.
        guard let sealed = Self.data(base64URL: token), Self.base64URL(sealed) == token,
            let box = try? AES.GCM.SealedBox(combined: sealed), let payload = try? AES.GCM.open(box, using: key)
        else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        guard let pass = try? decoder.decode(SandboxPreviewPass.self, from: payload), pass.kind == kind,
            pass.expiresAt > now
        else { return nil }
        return pass
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func data(base64URL text: String) -> Data? {
        let base64 = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        return Data(base64Encoded: base64 + String(repeating: "=", count: (4 - base64.count % 4) % 4))
    }
}

/// Decides whether a pass still opens its preview.
///
/// A page load is dozens of requests, so an answer is kept for a few seconds.
/// Losing access therefore takes that long to reach open previews.
actor SandboxPreviewAccess {
    static let defaultAnswerLifetime: Duration = .seconds(15)

    private struct Question: Hashable {
        let sandboxID: UUID
        let principalID: UUID
        let sessionEpoch: Int?
        let source: SandboxPreviewPass.Source
    }

    nonisolated let answerLifetime: Duration
    private let app: Application
    private var answers: [Question: (asked: ContinuousClock.Instant, answer: Task<Bool, any Error>)] = [:]

    init(app: Application, answerLifetime: Duration = SandboxPreviewAccess.defaultAnswerLifetime) {
        self.app = app
        self.answerLifetime = answerLifetime
    }

    /// Returns once `pass` has expired or its holder has lost access.
    ///
    /// Not being able to find out is no reason to cut a connection; requests
    /// that arrive meanwhile are refused.
    nonisolated func lapse(of pass: SandboxPreviewPass) async throws {
        while pass.expiresAt > Date() {
            try await Task.sleep(for: min(answerLifetime, .seconds(pass.expiresAt.timeIntervalSinceNow)))
            if let isAllowed = try? await allows(pass), !isAllowed { return }
        }
    }

    func allows(_ pass: SandboxPreviewPass) async throws -> Bool {
        let now = ContinuousClock.now
        answers = answers.filter { now - $0.value.asked < answerLifetime }
        let question = Question(
            sandboxID: pass.target.sandboxID, principalID: pass.principalID, sessionEpoch: pass.sessionEpoch,
            source: pass.source)
        if let known = answers[question] { return try await known.answer.value }
        let answer = Task { [app] in try await Self.decide(pass, app: app) }
        answers[question] = (now, answer)
        do {
            return try await answer.value
        } catch {
            answers[question] = nil
            throw error
        }
    }

    private static func decide(_ pass: SandboxPreviewPass, app: Application) async throws -> Bool {
        guard let principal = IAMPrincipal.requestPrincipal(type: pass.principalType, id: pass.principalID) else {
            return false
        }
        if principal.type == .user {
            guard let user = try await User.find(principal.id, on: app.db), user.disabledAt == nil,
                user.sessionEpoch == pass.sessionEpoch
            else { return false }
        }
        // A preview ends with the sign-in that asked for it, and can do no more
        // than that.
        var restriction = CredentialRestriction.unrestricted
        var credential: CredentialReference?
        switch pass.source {
        case .session(let id):
            // An open preview asks this all the time, which must not keep an
            // idle session from expiring.
            let sessionID = SessionID(string: id)
            guard let data = try await app.peekSession(sessionID),
                Session(id: sessionID, data: data).authenticated(User.self) == principal.id
            else { return false }
        case .workload(let spiffeID):
            guard try await WorkloadRegistry.resolve(spiffeID: spiffeID, on: app.db)?.principal == principal else {
                return false
            }
        case .apiKey(let id):
            guard let key = try await APIKey.find(id, on: app.db), key.isValid else { return false }
            restriction = key.restriction
            credential = CredentialReference(kind: .apiKey, id: id)
        case .cliSession(let id):
            guard let session = try await CLISession.find(id, on: app.db), !session.isRevoked else { return false }
            restriction = session.restriction
            credential = CredentialReference(kind: .cliSession, id: id)
        }
        guard try await Sandbox.find(pass.target.sandboxID, on: app.db) != nil else { return false }
        return try await IAMAuthorizer.authorize(
            principal: principal, action: "sandbox:exec",
            node: IAMNode(type: .sandbox, id: pass.target.sandboxID),
            context: IAMCheckContext(path: "sandbox-preview", method: "GET", requestID: nil),
            state: IAMRequestAuthState(restriction: restriction, credential: credential),
            app: app, db: app.db
        ).allowed
    }
}
