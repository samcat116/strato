import Crypto
import Fluent
import Foundation
import StratoShared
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
    typealias Source = RequestSignIn.Source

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

    var signIn: RequestSignIn {
        RequestSignIn(
            principalType: principalType, principalID: principalID, sessionEpoch: sessionEpoch, source: source)
    }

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
        return Base64URL.encode(sealed)
    }

    /// The pass in `token`, unless it is forged, of another kind or expired.
    func open(_ token: String, as kind: SandboxPreviewPass.Kind, now: Date = Date()) -> SandboxPreviewPass? {
        // One pass has one spelling, or a used ticket could be spelled anew.
        guard let sealed = Base64URL.decode(token), Base64URL.encode(sealed) == token,
            let box = try? AES.GCM.SealedBox(combined: sealed), let payload = try? AES.GCM.open(box, using: key)
        else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        guard let pass = try? decoder.decode(SandboxPreviewPass.self, from: payload), pass.kind == kind,
            pass.expiresAt > now
        else { return nil }
        return pass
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
        let signIn: RequestSignIn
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
        let question = Question(sandboxID: pass.target.sandboxID, signIn: pass.signIn)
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
        guard try await Sandbox.find(pass.target.sandboxID, on: app.db) != nil else { return false }
        return try await pass.signIn.allows(
            "sandbox:exec", on: IAMNode(type: .sandbox, id: pass.target.sandboxID), path: "sandbox-preview",
            app: app)
    }
}
