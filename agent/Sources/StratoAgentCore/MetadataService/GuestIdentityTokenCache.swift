import Foundation
import StratoShared

/// The one privileged operation the guest-facing metadata listener may ask of
/// its parent agent. Keeping it as a closure-sized capability means the child
/// does not receive the agent's SPIFFE key material or control-plane client.
public struct GuestIdentityMinter: Sendable {
    public typealias Operation = @Sendable (UUID, String, Int) async throws -> GuestJWTSVIDResponse
    public typealias BucketOperation = @Sendable (UUID) async throws -> TemporaryS3Credentials

    private let operation: Operation
    private let bucketOperation: BucketOperation

    public init(
        _ operation: @escaping Operation,
        bucketCredentials: @escaping BucketOperation = { _ in throw GuestIdentityMintingError.unavailable }
    ) {
        self.operation = operation
        self.bucketOperation = bucketCredentials
    }

    /// The VM's temporary S3 credentials (#1682).
    public func bucketCredentials(vmId: UUID) async throws -> TemporaryS3Credentials {
        try await bucketOperation(vmId)
    }

    public func mint(vmId: UUID, audience: String, ttlSeconds: Int) async throws -> GuestJWTSVIDResponse {
        try await operation(vmId, audience, ttlSeconds)
    }
}

public enum GuestIdentityMintingError: Error, Sendable, Equatable {
    case unavailable
    case invalidResponse
    /// The host's clock is too far from the control plane's to use the token.
    /// The offset is positive when the host is ahead.
    case clockMismatch(hostOffset: TimeInterval)
}

extension GuestIdentityMintingError: CustomStringConvertible {
    public var description: String {
        switch self {
        case .unavailable: return "unavailable"
        case .invalidResponse: return "invalidResponse"
        case .clockMismatch(let offset):
            let seconds = String(format: "%.1f", abs(offset))
            return "this host's clock is \(seconds) seconds \(offset < 0 ? "behind" : "ahead of") "
                + "the control plane's; check time synchronization"
        }
    }
}

/// Agent-side JWT-SVID cache, keyed by the authority boundary the issue names:
/// one VM and one audience. Entries refresh at half-life, but a failed refresh
/// falls back to the cached bearer credential only while it is still valid.
public actor GuestIdentityTokenCache {
    private struct Key: Hashable, Sendable {
        let vmId: UUID
        let audience: String
    }

    /// Both times are on the host's clock.
    private struct Entry: Sendable {
        let response: GuestJWTSVIDResponse
        let refreshAfter: Date
        let expiresAt: Date
        let policy: IdentityPolicy
    }

    private struct Pending: Sendable {
        let id: UUID
        let policy: IdentityPolicy
        let startedAt: Date
        let task: Task<GuestJWTSVIDResponse, Error>
    }

    /// How much of a clock difference between the host and the control plane is
    /// corrected for.
    static let clockTolerance: TimeInterval = 60

    private var entries: [Key: Entry] = [:]
    private var inFlight: [Key: Pending] = [:]
    private let currentDate: @Sendable () -> Date

    public init() {
        self.currentDate = { Date() }
    }

    init(currentDate: @escaping @Sendable () -> Date) {
        self.currentDate = currentDate
    }

    public func token(
        vmId: UUID,
        audience: String,
        policy: IdentityPolicy,
        now: Date,
        minter: GuestIdentityMinter
    ) async throws -> GuestJWTSVIDResponse {
        let key = Key(vmId: vmId, audience: audience)
        let cached = entries[key]
        if let cached, cached.policy == policy, now < cached.refreshAfter {
            return cached.response
        }

        let ttl = min(900, max(1, min(300, policy.hasTtlSeconds ? Int(policy.ttlSeconds) : 300)))
        let pending: Pending
        let task: Task<GuestJWTSVIDResponse, Error>
        if let existing = inFlight[key], existing.policy == policy {
            pending = existing
            task = existing.task
        } else {
            inFlight[key]?.task.cancel()
            // The endpoint exposes no TTL input. Five minutes is therefore the
            // requested default, reduced by a stricter policy if one exists;
            // the hard 15-minute ceiling remains defense in depth.
            task = Task {
                try await minter.mint(vmId: vmId, audience: audience, ttlSeconds: ttl)
            }
            pending = Pending(id: UUID(), policy: policy, startedAt: now, task: task)
            inFlight[key] = pending
        }

        do {
            let response = try await task.value
            let completedAt = max(now, currentDate())
            if inFlight[key]?.id == pending.id { inFlight.removeValue(forKey: key) }
            guard !task.isCancelled else { throw CancellationError() }
            let issuedAt = response.issuedAt ?? completedAt
            let lifetime = response.expiresAt.timeIntervalSince(issuedAt)
            guard response.spiffeId == policy.spiffeID,
                response.audiences == [audience],
                lifetime <= TimeInterval(ttl)
            else {
                throw GuestIdentityMintingError.invalidResponse
            }
            let window = try Self.hostWindow(
                issuedAt: issuedAt, lifetime: lifetime,
                requestedAt: pending.startedAt, completedAt: completedAt)
            entries[key] = Entry(
                response: response, refreshAfter: window.issuedAt.addingTimeInterval(lifetime / 2),
                expiresAt: window.expiresAt, policy: policy)
            return response
        } catch {
            let completedAt = max(now, currentDate())
            if inFlight[key]?.id == pending.id { inFlight.removeValue(forKey: key) }
            if let cached, cached.policy == policy, completedAt < cached.expiresAt {
                return cached.response
            }
            throw error
        }
    }

    /// Translates a token's times from the control plane's clock to the host's.
    ///
    /// The token was issued between the request and its answer, so an issue time
    /// outside that span shows that the clocks differ. Where in the span it was
    /// issued is unknown, so the times returned here, which limit reuse from the
    /// cache, count from the request: a slow answer ends the cached token early,
    /// never late. A fresh token is refused only when it must have expired. A
    /// host that is ahead by more than the tolerance still gets the token while
    /// it has time left after the largest correction.
    private static func hostWindow(
        issuedAt: Date, lifetime: TimeInterval, requestedAt: Date, completedAt: Date
    ) throws -> (issuedAt: Date, expiresAt: Date) {
        let behind = issuedAt.timeIntervalSince(completedAt)
        guard behind <= clockTolerance else {
            throw GuestIdentityMintingError.clockMismatch(hostOffset: -behind)
        }
        let ahead = requestedAt.timeIntervalSince(issuedAt)
        let freshUntil = issuedAt.addingTimeInterval(min(max(0, ahead), clockTolerance) + lifetime)
        guard freshUntil > completedAt else {
            throw ahead > clockTolerance
                ? GuestIdentityMintingError.clockMismatch(hostOffset: ahead)
                : GuestIdentityMintingError.invalidResponse
        }
        // SPIRE cuts times down to whole seconds, so the issue time can be up to
        // a second before the request on clocks that agree.
        let hostIssuedAt = issuedAt.addingTimeInterval(min(ahead - 1, clockTolerance))
        return (hostIssuedAt, hostIssuedAt.addingTimeInterval(lifetime))
    }

    /// Drop credentials and work that no longer match the authoritative policy.
    public func retain(policies: [UUID: IdentityPolicy]) {
        entries = entries.filter { key, entry in
            policies[key.vmId] == entry.policy && entry.policy.audiences.values.contains(key.audience)
        }
        for (key, pending) in inFlight
        where policies[key.vmId] != pending.policy || !pending.policy.audiences.values.contains(key.audience) {
            pending.task.cancel()
            inFlight.removeValue(forKey: key)
        }
    }
}
