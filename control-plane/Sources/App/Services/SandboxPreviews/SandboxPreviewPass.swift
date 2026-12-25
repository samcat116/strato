import Crypto
import Fluent
import Foundation
import Vapor

/// What a browser holds to see a preview: the port it is for and who asked for
/// it. Signed by Strato, and checked again on every request, so it stops
/// working when its holder loses access.
struct SandboxPreviewPass: Codable, Equatable, Sendable {
    enum Kind: String, Codable {
        /// In an address, to be exchanged for a cookie at once.
        case ticket
        /// In the cookie or the header that comes with every request.
        case access
    }

    static let ticketLifetime: TimeInterval = 60
    static let accessLifetime: TimeInterval = 12 * 60 * 60

    var kind: Kind
    let target: SandboxPreviewTarget
    let principalType: IAMPrincipalType
    let principalID: UUID
    /// For users: signing out everywhere ends their previews too.
    let sessionEpoch: Int?
    /// The API key or CLI session that asked, when it was one of those.
    let credentialKind: CredentialReference.Kind?
    let credentialID: UUID?
    /// When the access token that asked runs out, if it does so by itself.
    var credentialExpiresAt: Date?
    /// Where a ticket leads.
    var path: String?
    var expiresAt: Date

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

/// Signs and checks passes.
struct SandboxPreviewSigner: Sendable {
    let key: SymmetricKey

    func sign(_ pass: SandboxPreviewPass) throws -> String {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        let payload = Self.base64URL(try encoder.encode(pass))
        let code = HMAC<SHA256>.authenticationCode(for: Data(payload.utf8), using: key)
        return payload + "." + Self.base64URL(Data(code))
    }

    /// The pass in `token`, unless it is forged, of another kind or expired.
    func verify(_ token: String, as kind: SandboxPreviewPass.Kind, now: Date = Date()) -> SandboxPreviewPass? {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2, let payload = Self.data(base64URL: parts[0]), let code = Self.data(base64URL: parts[1]),
            HMAC<SHA256>.isValidAuthenticationCode(code, authenticating: Data(parts[0].utf8), using: key)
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

    private static func data(base64URL text: Substring) -> Data? {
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
        let credentialID: UUID?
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
            credentialID: pass.credentialID)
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
        // A preview that an API key or the CLI asked for can do no more than
        // that credential, and ends with it.
        var restriction = CredentialRestriction.unrestricted
        switch pass.credentialKind {
        case nil: break
        case .apiKey:
            guard let key = try await APIKey.find(pass.credentialID, on: app.db), key.isValid else { return false }
            restriction = key.restriction
        case .cliSession:
            guard let session = try await CLISession.find(pass.credentialID, on: app.db), !session.isRevoked else {
                return false
            }
            restriction = session.restriction
        }
        guard try await Sandbox.find(pass.target.sandboxID, on: app.db) != nil else { return false }
        return try await IAMAuthorizer.authorize(
            principal: principal, action: "sandbox:exec",
            node: IAMNode(type: .sandbox, id: pass.target.sandboxID),
            context: IAMCheckContext(path: "sandbox-preview", method: "GET", requestID: nil),
            state: IAMRequestAuthState(
                restriction: restriction,
                credential: pass.credentialKind.map { CredentialReference(kind: $0, id: pass.credentialID) }),
            app: app, db: app.db
        ).allowed
    }
}
