import Foundation
import NIOConcurrencyHelpers
import StratoShared

/// Counts what happens to this host's guest identities, for the health block of
/// the heartbeat (STR-175).
///
/// One per agent, shared by everything that obtains or delivers certificates.
/// It is a lock around numbers, so that counting never waits and reading never
/// has to ask a guest or the control plane anything.
public final class GuestIdentityMeter: Sendable {
    /// How a request to the control plane ended. Which refusal it was stays in
    /// the control plane's own metrics.
    enum RequestOutcome: Sendable {
        case issued
        /// The control plane says that this host may not have the certificate.
        case refused
        /// It answered, but could not sign one now.
        case unavailable
        case unreachable
        /// The answer was not a usable certificate for this guest.
        case rejected
    }

    enum Operation: Hashable, Sendable {
        case issue
        case renew
    }

    /// The way from the host to a guest's Workload API client.
    enum ChannelState: Sendable {
        case connected
        /// The guest's side is of a version that this host can't serve.
        case incompatible
    }

    private struct Counts {
        var requests: [Operation: GuestCertificateRequestCounts] = [:]
        var openStreams: Int64 = 0
        var undelivered: Int64 = 0
    }

    private struct State {
        var counts: [GuestWorkload.Kind: Counts] = [:]
        /// By owner, not by guest: a replaced channel may close after its
        /// successor has opened.
        var channels: [UUID: (guest: GuestWorkload, state: ChannelState)] = [:]
    }

    private let state = NIOLockedValueBox(State())

    public init() {}

    // MARK: - Counting

    func request(
        _ operation: Operation, for guest: GuestWorkload, ended outcome: RequestOutcome, after time: Duration
    ) {
        count(guest) { counts in
            var requests = counts.requests[operation] ?? .none
            switch outcome {
            case .issued: requests.issued += 1
            case .refused: requests.refused += 1
            case .unavailable: requests.unavailable += 1
            case .unreachable: requests.unreachable += 1
            case .rejected: requests.rejected += 1
            }
            requests.seconds += time / .seconds(1)
            counts.requests[operation] = requests
        }
    }

    func streamOpened(for guest: GuestWorkload) { count(guest) { $0.openStreams += 1 } }
    func streamClosed(for guest: GuestWorkload) { count(guest) { $0.openStreams -= 1 } }

    /// A credential was withheld because its delivery could not be recorded.
    func deliveryFailed(for guest: GuestWorkload) { count(guest) { $0.undelivered += 1 } }

    /// - Parameter state: nil for a channel that is closed or not working yet.
    func channel(_ owner: UUID, of guest: GuestWorkload, is state: ChannelState?) {
        self.state.withLockedValue { $0.channels[owner] = state.map { (guest, $0) } }
    }

    private func count(_ guest: GuestWorkload, _ change: (inout Counts) -> Void) {
        state.withLockedValue { change(&$0.counts[guest.kind, default: Counts()]) }
    }

    // MARK: - Reporting

    /// What one guest that should have a certificate looks like now.
    struct Guest {
        let workload: GuestWorkload
        let credential: (notAfter: Date, obtainedAt: Date, trustDomain: String, bundleSequence: UInt64)?
        let isRefused: Bool
        let failingSince: Date?
    }

    /// Nil for a host that has had nothing to do with guest identities since it
    /// started, which then gets no metrics about them.
    func health(of guests: [Guest], at now: Date) -> GuestIdentityHealth? {
        let state = state.withLockedValue { $0 }
        var newest: [String: UInt64] = [:]
        for credential in guests.compactMap(\.credential) {
            newest[credential.trustDomain] = max(newest[credential.trustDomain] ?? 0, credential.bundleSequence)
        }
        func kind(_ kind: GuestWorkload.Kind) -> GuestIdentityKindHealth? {
            let guests = guests.filter { $0.workload.kind == kind }
            guard !guests.isEmpty || state.counts[kind] != nil else { return nil }
            return Self.health(
                of: guests, counts: state.counts[kind] ?? Counts(), channels: state.channels.values.map { $0 },
                newestBundles: newest, at: now)
        }
        let vms = kind(.vm), sandboxes = kind(.sandbox)
        guard vms != nil || sandboxes != nil else { return nil }
        return GuestIdentityHealth(vms: vms, sandboxes: sandboxes)
    }

    private static func health(
        of guests: [Guest], counts: Counts, channels: [(guest: GuestWorkload, state: ChannelState)],
        newestBundles: [String: UInt64], at now: Date
    ) -> GuestIdentityKindHealth {
        var health = GuestIdentityKindHealth(
            issues: counts.requests[.issue] ?? .none, renewals: counts.requests[.renew] ?? .none,
            openStreams: counts.openStreams, undelivered: counts.undelivered)
        for guest in guests {
            if let credential = guest.credential, credential.notAfter > now {
                // Renewal starts with two fifths of the lifetime left at the
                // latest, so less than a third means that it isn't working.
                let lifetime = credential.notAfter.timeIntervalSince(credential.obtainedAt)
                if credential.notAfter.timeIntervalSince(now) < lifetime / 3 {
                    health.expiring += 1
                } else {
                    health.ready += 1
                }
                if credential.bundleSequence < newestBundles[credential.trustDomain] ?? 0 {
                    health.outdatedBundles += 1
                }
                health.oldestBundleAgeSeconds = max(
                    health.oldestBundleAgeSeconds, now.timeIntervalSince(credential.obtainedAt))
            } else if guest.isRefused {
                health.refused += 1
            } else {
                health.issuing += 1
            }
            if let since = guest.failingSince {
                health.failing += 1
                health.longestFailureSeconds = max(health.longestFailureSeconds, now.timeIntervalSince(since))
            }

            let states = channels.filter { $0.guest == guest.workload }.map(\.state)
            if states.contains(.connected) {
                health.channelsConnected += 1
            } else if states.contains(.incompatible) {
                health.channelsIncompatible += 1
            } else {
                health.channelsMissing += 1
            }
        }
        return health
    }
}
