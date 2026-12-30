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
    /// back through the authentication middleware that calls into here. It
    /// signs with the key of the login that it refreshes.
    private let tokenEndpoint: @Sendable (ProofSigner?) -> any APIProtocol

    private let onInterruptedRefresh: @Sendable () -> Void
    private var cached: StoredCredentials?
    /// Kept as long as the key stays the same, because it knows the time.
    private var signer: (key: DeviceKey, signer: ProofSigner)?
    private var rotating = false
    private var waiters: [UUID: CheckedContinuation<StoredCredentials, any Error>] = [:]

    public init(
        contextName: String, store: CredentialStore,
        tokenEndpoint: @escaping @Sendable (ProofSigner?) -> any APIProtocol,
        onInterruptedRefresh: @escaping @Sendable () -> Void = {}
    ) {
        self.onInterruptedRefresh = onInterruptedRefresh
        self.contextName = contextName
        self.store = store
        self.tokenEndpoint = tokenEndpoint
    }

    /// What to authorize the next request with. Refreshes proactively when the
    /// stored expiry has already passed — cheaper than eating a guaranteed 401
    /// round-trip.
    public func authorization() async throws -> RequestAuthorization {
        let credentials = try current()
        guard let expiresAt = credentials.expiresAt, expiresAt < Date() else {
            return try authorization(with: credentials)
        }
        return try authorization(with: await refreshed(replacing: credentials.accessToken))
    }

    /// What to retry with after the token of `stale` was rejected. Returns
    /// immediately when another request already rotated the pair.
    public func renewedAuthorization(replacing stale: RequestAuthorization) async throws -> RequestAuthorization {
        try authorization(with: await refreshed(replacing: stale.accessToken))
    }

    private func authorization(with credentials: StoredCredentials) throws -> RequestAuthorization {
        RequestAuthorization(accessToken: credentials.accessToken, signer: try signer(for: credentials))
    }

    private func signer(for credentials: StoredCredentials) throws -> ProofSigner? {
        guard let key = credentials.deviceKey else { return nil }
        if let signer, signer.key == key { return signer.signer }
        let new = try ProofSigner(key)
        signer = (key, new)
        return new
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
        if let serviceAccount = credentials.serviceAccount {
            guard let proofSigner = try signer(for: credentials) else {
                throw CLIError.notLoggedIn("The service account login has no DPoP key.")
            }
            let token = try await OutsideTokenFlow(client: tokenEndpoint(proofSigner)).exchange(serviceAccount)
            let updated = credentials.renewed(
                accessToken: token.accessToken,
                expiresAt: Date().addingTimeInterval(TimeInterval(token.expiresIn)))
            try store.store(updated, for: contextName)
            cached = updated
            return updated
        }
        guard let refreshToken = credentials.refreshToken else {
            throw CLIError.notLoggedIn("This login has no way to obtain another token.")
        }
        let output = try await tokenEndpoint(signer(for: credentials)).oauthToken(
            body: .urlEncodedForm(.init(grantType: .refreshToken, refreshToken: refreshToken)))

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
        case .tooManyRequests:
            throw CLIError.api(status: 429, message: "Could not refresh the session for context '\(contextName)'.")
        case .undocumented(let statusCode, _):
            // Anything else is the endpoint being unreachable, not a verdict on
            // the grant — a proxy 502 during a control-plane rollout, say. The
            // credentials stay on disk so the next invocation can retry rather
            // than sending the user back through the browser device flow.
            throw CLIError.api(
                status: statusCode,
                message: "Could not refresh the session for context '\(contextName)'.")
        case .unsupportedMediaType:
            // Not a verdict on the grant either.
            throw CLIError.api(
                status: 415,
                message: "Could not refresh the session for context '\(contextName)'.")
        }

        guard case .OAuthTokenResponse(let token) = try ok.body.json else {
            throw CLIError.unexpectedResponse("The server returned the wrong token type while refreshing.")
        }
        let updated = credentials.renewed(
            accessToken: token.accessToken,
            refreshToken: token.refreshToken,
            expiresAt: Date().addingTimeInterval(TimeInterval(token.expiresIn))
        )
        try store.store(updated, for: contextName)
        cached = updated
        return updated
    }
}
