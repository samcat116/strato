import Crypto
import Fluent
import Foundation
import SwiftSSF
import Vapor

/// Handles verified Security Event Tokens for one SSF stream (issue #38):
/// maps the SET's subject to a user in the stream's organization and applies
/// the response appropriate to each signal.
///
/// Signal → action mapping:
/// - CAEP `session-revoked`, RISC `sessions-revoked` (deprecated),
///   RISC `account-credential-change-required` → revoke all sessions
///   (advance the browser session epoch and revoke CLI sessions).
/// - RISC `credential-compromise` → revoke all sessions and deactivate the
///   user's API keys.
/// - RISC `account-disabled`, `account-purged` → disable the account and
///   revoke sessions. Purge never deletes data automatically — deletion is
///   destructive and stays a human decision.
/// - RISC `account-enabled` → re-enable the account.
/// - SSF `verification` → mark the stream verified.
/// - Everything else is audited and otherwise ignored.
///
/// Every received event and every applied action is recorded through the
/// audit service. A signal that a transmitter delivers again is applied once
/// (it is remembered for a day). Failures on one event type don't block the others in the
/// same SET.
struct SSFSignalProcessor: SSFEventHandler {
    let app: Application
    let streamID: UUID
    let organizationID: UUID

    func handleEvent(_ token: SecurityEventToken) async throws {
        let types = token.payload.eventTypes
        await audit(
            "ssf.event_received",
            metadata: [
                "jti": token.payload.jti,
                "iss": token.payload.iss.absoluteString,
                "eventTypes": types.joined(separator: ","),
            ])
        await touchStream()

        for type in types {
            switch type {
            case SSFEventTypes.verification:
                await markStreamVerified()
            case SSFEventTypes.streamUpdated:
                // Level-triggered stream state changes (paused/disabled) are
                // informational for us: polling reacts to errors, push simply
                // stops arriving. Audit and move on.
                await audit("ssf.stream_updated", metadata: ["jti": token.payload.jti])
            default:
                await handleSecuritySignal(type, token: token)
            }
        }
    }

    func handleError(_ error: SSFError, token: SecurityEventToken?) async {
        app.logger.warning(
            "SSF event processing failed",
            metadata: [
                "streamID": .string(streamID.uuidString),
                "error": .string("\(error)"),
            ])
        await audit("ssf.event_error", metadata: ["error": "\(error)"])
    }

    // MARK: - Signal dispatch

    private func handleSecuritySignal(_ type: String, token: SecurityEventToken) async {
        do {
            guard let user = try await resolveSubject(for: type, in: token) else {
                await audit(
                    "ssf.subject_unmatched",
                    metadata: ["jti": token.payload.jti, "eventType": type])
                return
            }

            let userID = try user.requireID()
            let applied = try await app.db.transaction { db -> [AppliedAction]? in
                try await claim(type, of: token, on: db)
                try await SystemAdmins.lock(on: db)
                guard try await !SystemAdmins.contains(userID, on: db) else { return [] }
                // Read again under the lock: another signal may have changed
                // the account since the subject was looked up.
                guard try await User.lockRow(userID, on: db), let user = try await User.find(userID, on: db)
                else { return [] }
                return try await apply(type, to: user, on: db)
            }
            guard let applied else {
                await audit(
                    "ssf.event_ignored",
                    metadata: [
                        "jti": token.payload.jti,
                        "eventType": type,
                        "targetUserID": userID.uuidString,
                    ])
                return
            }
            for action in applied {
                await audit(action.auditType, user: user, eventType: type, extra: action.metadata)
            }
        } catch is IdempotencyReplayRequired {
            await audit("ssf.event_repeated", metadata: ["jti": token.payload.jti, "eventType": type])
        } catch {
            app.logger.error(
                "SSF signal handler failed",
                metadata: [
                    "streamID": .string(streamID.uuidString),
                    "eventType": .string(type),
                    "error": .string("\(error)"),
                ])
            await audit("ssf.event_error", metadata: ["eventType": type, "error": "\(error)"])
        }
    }

    // MARK: - Actions

    private struct AppliedAction: Sendable {
        let auditType: String
        var metadata: [String: String] = [:]
    }

    /// Takes this signal for this transaction, or throws
    /// `IdempotencyReplayRequired` when it was already applied. Transmitters
    /// deliver a SET again when they miss the first answer, and applying it
    /// again would end the sessions that the user has opened since.
    private func claim(_ type: String, of token: SecurityEventToken, on db: any Database) async throws {
        let digest = Data(SHA256.hash(data: Data("\(streamID)\n\(token.payload.jti)\n\(type)".utf8)))
        try await IdempotencyService.reserve(
            IdempotencyRequestContext(
                actor: .system, key: "ssf:" + digest.map { String(format: "%02x", $0) }.joined(),
                requestDigest: digest),
            actor: .system, on: db)
    }

    /// Returns nil for a signal that calls for no action.
    private func apply(_ type: String, to user: User, on db: any Database) async throws -> [AppliedAction]? {
        switch type {
        case CAEPEventTypes.sessionRevoked,
            RISCEventTypes.sessionsRevoked,
            RISCEventTypes.accountCredentialChangeRequired:
            try await invalidateSessions(of: user, on: db)
            return [AppliedAction(auditType: "ssf.sessions_revoked")]

        case RISCEventTypes.credentialCompromise:
            try await invalidateSessions(of: user, on: db)
            let deactivated = try await deactivateAPIKeys(of: user, on: db)
            return [AppliedAction(auditType: "ssf.sessions_revoked")]
                + (deactivated == 0
                    ? []
                    : [
                        AppliedAction(
                            auditType: "ssf.api_keys_deactivated", metadata: ["deactivatedKeys": "\(deactivated)"])
                    ])

        case RISCEventTypes.accountDisabled, RISCEventTypes.accountPurged:
            if user.disabledAt == nil {
                user.disabledAt = Date()
            }
            try await invalidateSessions(of: user, on: db)
            return [AppliedAction(auditType: "ssf.user_disabled")]

        case RISCEventTypes.accountEnabled:
            guard user.disabledAt != nil, user.scimActive else { return [] }
            user.disabledAt = nil
            try await user.save(on: db)
            return [AppliedAction(auditType: "ssf.user_enabled")]

        default:
            return nil
        }
    }

    /// Persist the epoch, any pending disable, and CLI revocations together.
    /// Both access and refresh token checks consult revokedAt.
    private func invalidateSessions(of user: User, on db: any Database) async throws {
        user.sessionEpoch += 1
        try await user.save(on: db)
        try await CLISession.query(on: db)
            .filter(\.$user.$id == user.requireID())
            .filter(\.$revokedAt == nil)
            .set(\.$revokedAt, to: Date())
            .update()
    }

    private func deactivateAPIKeys(of user: User, on db: any Database) async throws -> Int {
        let keys = try await APIKey.query(on: db)
            .filter(\.$user.$id == user.requireID())
            .filter(\.$isActive == true)
            .all()
        for key in keys {
            key.isActive = false
            try await key.save(on: db)
        }
        return keys.count
    }

    // MARK: - Subject resolution

    /// Resolve the SET's subject to a user, requiring membership in the
    /// stream's organization: a transmitter configured for one org must never
    /// act on another org's users.
    private func resolveSubject(for eventType: String, in token: SecurityEventToken) async throws -> User? {
        var subject = token.payload.sub_id
        if subject == nil, let claims = token.payload.events[eventType] {
            // RISC-style SETs may carry the subject inside the event payload
            // rather than as a top-level sub_id claim.
            subject = decodeSubject(claims["subject"]) ?? decodeSubject(claims["sub_id"])
        }
        guard let subject else { return nil }
        guard let user = try await findUser(matching: subject) else { return nil }

        let membership = try await UserOrganization.query(on: app.db)
            .filter(\.$user.$id == user.requireID())
            .filter(\.$organization.$id == organizationID)
            .first()
        guard membership != nil, try await !SystemAdmins.contains(user.requireID(), on: app.db) else { return nil }

        // Membership grants access to the organization, never control of a
        // global identity. Ignore legacy links on locally created accounts.
        if user.isProvisionedBySCIM(in: organizationID) { return user }
        guard user.source == .oidc, user.oidcSubject != nil,
            let providerID = user.$oidcProvider.id,
            let provider = try await OIDCProvider.find(providerID, on: app.db),
            provider.$organization.id == organizationID
        else { return nil }
        return user
    }

    private func findUser(matching subject: SubjectIdentifier) async throws -> User? {
        switch subject.format {
        case "email":
            guard let email = subject.string("email") else { return nil }
            return try await User.query(on: app.db)
                .filter(\.$email == email)
                .first()

        case "opaque":
            // Opaque ids are only meaningful when the transmitter echoes our
            // own user ids back (e.g. subjects we added to the stream).
            guard let raw = subject.string("id"), let id = UUID(uuidString: raw) else { return nil }
            return try await User.find(id, on: app.db)

        case "iss_sub":
            // OIDC subs are only unique per issuer, so the lookup must be
            // scoped: the user's OIDC provider has to belong to the stream's
            // organization and be for the subject's issuer. Ambiguity fails
            // safe (no action).
            guard let sub = subject.string("sub"), let iss = subject.string("iss") else { return nil }
            let candidates = try await User.query(on: app.db)
                .filter(\.$oidcSubject == sub)
                .with(\.$oidcProvider)
                .all()
            let matches = candidates.filter { user in
                guard let provider = user.oidcProvider,
                    provider.$organization.id == organizationID
                else { return false }
                return Self.providerMatchesIssuer(provider, issuer: iss)
            }
            return matches.count == 1 ? matches.first : nil

        case "complex":
            guard let userSubject = subject.subject("user") else { return nil }
            return try await findUser(matching: userSubject)

        case "aliases":
            guard let members = try? decodeAliases(subject) else { return nil }
            for alias in members {
                if let user = try await findUser(matching: alias) {
                    return user
                }
            }
            return nil

        default:
            return nil
        }
    }

    /// Whether an OIDC provider is for the given issuer. Providers don't
    /// store the issuer directly, but every configured endpoint lives under
    /// it: the discovery URL is `<issuer>/.well-known/openid-configuration`,
    /// and the authorization/token/JWKS endpoints are issuer-rooted.
    static func providerMatchesIssuer(_ provider: OIDCProvider, issuer: String) -> Bool {
        let normalizedIssuer = issuer.hasSuffix("/") ? String(issuer.dropLast()) : issuer
        let endpoints = [
            provider.discoveryURL, provider.authorizationEndpoint,
            provider.tokenEndpoint, provider.jwksURI,
        ]
        return endpoints.contains { endpoint in
            guard let endpoint else { return false }
            return endpoint == normalizedIssuer
                || endpoint.hasPrefix(normalizedIssuer + "/")
        }
    }

    private func decodeAliases(_ subject: SubjectIdentifier) throws -> [SubjectIdentifier] {
        guard let raw = subject.members["identifiers"] else { return [] }
        let data = try JSONEncoder().encode(raw)
        return try JSONDecoder().decode([SubjectIdentifier].self, from: data)
    }

    // swift-ssf#16 replaced the untyped `AnyCodable` event claims with
    // `JSONValue`, which carries its own JSON round-trip.
    private func decodeSubject(_ value: JSONValue?) -> SubjectIdentifier? {
        guard let value else { return nil }
        return try? value.decode(as: SubjectIdentifier.self)
    }

    // MARK: - Stream row updates

    private func touchStream() async {
        guard let stream = try? await SSFStream.find(streamID, on: app.db) else { return }
        stream.lastEventAt = Date()
        stream.lastError = nil
        try? await stream.save(on: app.db)
    }

    private func markStreamVerified() async {
        guard let stream = try? await SSFStream.find(streamID, on: app.db) else { return }
        stream.verifiedAt = Date()
        try? await stream.save(on: app.db)
        await audit("ssf.stream_verified", metadata: [:])
    }

    // MARK: - Audit

    private func audit(_ type: String, metadata: [String: String]) async {
        var metadata = metadata
        metadata["ssfStreamID"] = streamID.uuidString
        await app.audit.record(
            AuditRecord(
                eventType: type,
                organizationID: organizationID,
                resourceType: "ssf_stream",
                resourceID: streamID.uuidString,
                metadata: metadata
            ))
    }

    private func audit(_ type: String, user: User, eventType: String, extra: [String: String] = [:]) async {
        var metadata = extra
        metadata["eventType"] = eventType
        metadata["targetUserID"] = user.id?.uuidString ?? ""
        metadata["targetUsername"] = user.username
        await audit(type, metadata: metadata)
    }
}
