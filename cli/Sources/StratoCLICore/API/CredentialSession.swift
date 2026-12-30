import Foundation
import StratoAPIClient

/// The stored token pair for one context, plus the rotation that keeps it
/// fresh.
///
/// Serialized as an actor so a burst of parallel calls can't race the refresh:
/// whoever hits the expired token first rotates it, everyone else awaits that
/// same rotation. Replaying an already-rotated refresh token revokes the
/// session server-side, so a duplicate refresh is not merely wasteful.
public actor CredentialSession {
    private let contextName: String
    private let store: CredentialStore
    /// Unauthenticated client for `/oauth/token`; the refresh must not run
    /// back through the authentication middleware that calls into here.
    private let tokenEndpoint: any APIProtocol

    private let onInterruptedRefresh: @Sendable () -> Void
    private var cached: StoredCredentials?
    private var rotating = false
    private var waiters: [UUID: CheckedContinuation<StoredCredentials, any Error>] = [:]

    public init(
        contextName: String, store: CredentialStore, tokenEndpoint: any APIProtocol,
        onInterruptedRefresh: @escaping @Sendable () -> Void = {}
    ) {
        self.onInterruptedRefresh = onInterruptedRefresh
        self.contextName = contextName
        self.store = store
        self.tokenEndpoint = tokenEndpoint
    }

    /// The token to sign the next request with. Refreshes proactively when the
    /// stored expiry has already passed — cheaper than eating a guaranteed 401
    /// round-trip.
    public func accessToken() async throws -> String {
        let credentials = try current()
        guard let expiresAt = credentials.expiresAt, expiresAt < Date() else {
            return credentials.accessToken
        }
        return try await refreshed(replacing: credentials.accessToken).accessToken
    }

    /// The token to retry with after `stale` was rejected. Returns immediately
    /// when another request already rotated the pair.
    public func refreshedAccessToken(replacing stale: String) async throws -> String {
        try await refreshed(replacing: stale).accessToken
    }

    private func refreshed(replacing stale: String) async throws -> StoredCredentials {
        if let cached, cached.accessToken != stale { return cached }
        // A caller's polling deadline can expire independently. The rotation
        // still owns its response and must persist it for the other callers.
        let id = UUID()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                waiters[id] = continuation
                if !rotating {
                    rotating = true
                    Task { await self.finishRotation() }
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
    }

    private func cancelWaiter(_ id: UUID) {
        guard let waiter = waiters.removeValue(forKey: id) else { return }
        // The CLI process can exit before an in-flight replacement reaches disk.
        if waiters.isEmpty { onInterruptedRefresh() }
        waiter.resume(throwing: CancellationError())
    }

    private func finishRotation() async {
        let result: Result<StoredCredentials, any Error>
        do { result = .success(try await rotate()) } catch { result = .failure(error) }
        rotating = false
        let pending = waiters
        waiters.removeAll()
        for waiter in pending.values { waiter.resume(with: result) }
    }

    private func current() throws -> StoredCredentials {
        if let cached { return cached }
        guard let credentials = try store.credentials(for: contextName) else {
            throw CLIError.notLoggedIn("No credentials for context '\(contextName)'.")
        }
        cached = credentials
        return credentials
    }

    private func rotate() async throws -> StoredCredentials {
        let stale = try current()
        return try await RefreshLock.withLock(in: store.directory) {
            guard let stored = try store.credentials(for: contextName) else {
                cached = nil
                throw CLIError.notLoggedIn("No credentials for context '\(contextName)'.")
            }
            // Another process refreshed the login while this one waited.
            if stored.accessToken != stale.accessToken, stored.expiresAt.map({ $0 > Date() }) ?? true {
                cached = stored
                return stored
            }
            return try await rotate(stored)
        }
    }

    private func rotate(_ credentials: StoredCredentials) async throws -> StoredCredentials {
        let output = try await tokenEndpoint.oauthToken(
            body: .urlEncodedForm(.init(grantType: .refreshToken, refreshToken: credentials.refreshToken)))

        let ok: Operations.OauthToken.Output.Ok
        switch output {
        case .ok(let response):
            ok = response
        case .badRequest:
            // The server *rejected* the grant: the session is revoked, expired,
            // or was rotated elsewhere. Stale credentials are useless now.
            try? store.delete(for: contextName)
            cached = nil
            throw CLIError.notLoggedIn("Your session for context '\(contextName)' has expired or been revoked.")
        case .undocumented(let statusCode, _):
            // Anything else is the endpoint being unreachable, not a verdict on
            // the grant — a proxy 502 during a control-plane rollout, say. The
            // credentials stay on disk so the next invocation can retry rather
            // than sending the user back through the browser device flow.
            throw CLIError.api(
                status: statusCode,
                message: "Could not refresh the session for context '\(contextName)'.")
        }

        let token = try ok.body.json
        let updated = StoredCredentials(
            accessToken: token.accessToken,
            refreshToken: token.refreshToken,
            expiresAt: Date().addingTimeInterval(TimeInterval(token.expiresIn))
        )
        try store.store(updated, for: contextName)
        cached = updated
        return updated
    }
}
