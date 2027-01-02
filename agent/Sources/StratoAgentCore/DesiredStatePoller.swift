import Foundation
import Logging
import StratoShared

/// One long-poll response: the status, the ETag to echo on the next
/// conditional request, and the body (empty for `304`).
public struct DesiredStatePollResponse: Sendable {
    public let status: UInt
    public let etag: String?
    public let body: Data

    public init(status: UInt, etag: String?, body: Data) {
        self.status = status
        self.etag = etag
        self.body = body
    }
}

/// Fetches this agent's desired state from the control plane's long-poll
/// endpoint (ADR 0001 stage 10, STR-146), replacing the pushed `desired_state`
/// frame on the WebSocket.
///
/// The loop is deliberately dumb. It fetches, hands whatever comes back to the
/// ordinary inbound message path, and fetches again. There is no local model
/// of what the control plane thinks it has sent, no
/// reconstruction of missed updates, no ordering to preserve beyond the one the
/// message queue already provides — every response is the complete, current,
/// authoritative desired state.
///
/// ## The conditional/unconditional split
///
/// Most fetches carry `If-None-Match` so the control plane can park them and
/// answer `304`. That is a bandwidth optimization and nothing more, and the one
/// way to turn it into a correctness bug is to make *every* fetch conditional —
/// which is also the most natural way to write an HTTP client. If the server's
/// notion of "unchanged" is ever wrong (a stale digest, a bug in what gets
/// normalized out of it, a proxy rewriting ETags), an always-conditional client
/// receives `304` forever and the agent is stranded with no error anywhere.
///
/// So `fullRefetchInterval` is a hard rule, not a tuning knob: past it the next
/// fetch omits `If-None-Match` entirely and the control plane must answer with a
/// full payload. That bounds how long any conceivable ETag bug can hide.
///
/// ## Pacing
///
/// Every attempt that produces nothing the loop can act on — a thrown fetch,
/// but equally a `200` whose body will not decode, a wrong message type, a
/// `304` answering an unconditional request, or a status outside the contract
/// — backs off on one shared 1s → 30s doubling schedule (STR-291). The
/// unusable-response cases matter *more* than the transport ones: they drop
/// the ETag, which makes the next request unconditional, which the control
/// plane must answer with a freshly assembled full payload — and their trigger
/// is usually a property of the control plane's output, so it fires for every
/// agent in the site at once. Unpaced, that is a correlated full-assembly
/// storm against the database at the exact moment the control plane is
/// already in trouble. The backoff resets only on a response the loop could
/// actually use: a delivered `200`, or a `304` answering a conditional
/// request. The clock is generic rather than a concrete `ContinuousClock` so
/// tests can assert that schedule without sleeping it out for real.
public actor DesiredStatePoller<PollClock: Clock> where PollClock.Duration == Duration {
    /// One long-poll attempt. Injected so tests drive the loop without a socket.
    public typealias Fetcher = @Sendable (_ ifNoneMatch: String?) async throws -> DesiredStatePollResponse

    /// Where a received sync goes — in production, the ordinary inbound-message
    /// route and its `.desiredState` serialization lane.
    public typealias Deliver = @Sendable (MessageEnvelope) async -> Void

    /// How long between forced unconditional fetches. See the type doc: this
    /// is the correctness invariant, so it is short enough to bound an ETag
    /// bug to a few minutes and long enough that the steady state is still
    /// almost entirely `304`s. (Computed because generic types cannot hold
    /// static storage.)
    public static var defaultFullRefetchInterval: Duration { .seconds(300) }

    /// The floor under back-to-back conditional polls. A healthy control
    /// plane spends its hold window parked before answering a conditional
    /// `304`, so this normally costs nothing; it exists so a server or
    /// intermediary that answers instantly produces a bounded request rate
    /// instead of a hot loop. That safety used to be an assumption about the
    /// *server's* behavior held only in a comment here — this makes it true
    /// by construction.
    static var minimumConditionalPollInterval: Duration { .seconds(1) }

    private let fetch: Fetcher
    private let deliver: Deliver
    private let onUnchanged: @Sendable () async -> Void
    private let logger: Logger
    private let protocolAgreement: Strato_Agent_V1_ProtocolAgreement?
    private let fullRefetchInterval: Duration
    private let clock: PollClock
    private let randomUnit: @Sendable () -> Double
    private var currentFullRefetchInterval: Duration

    /// Backoff bounds for a failing poll, matching the WebSocket reconnect
    /// loop's shape so a control plane that is down produces one recognizable
    /// retry cadence rather than two.
    private static var initialBackoff: Duration { .seconds(1) }
    private static var maximumBackoff: Duration { .seconds(30) }

    private var lastETag: String?
    private var conditionalFetch: Task<DesiredStatePollResponse, any Error>?
    private var fullRefreshRequested = false

    // Each registration owns one poller. Retain only identities, never an
    // old desired payload or permission to replay its membership writes.
    private struct PendingPort: Hashable {
        let vmID: String
        let generation: Int64
        let interfaceID: String
    }

    private var awaitingAttachment = Set<PendingPort>()
    private var refreshed = Set<PendingPort>()

    /// Called on the desired-state lane after the network pass, before the
    /// VM lane starts. Duplicate full deliveries cannot rearm a blocked port.
    public func noteMembershipPass(vms: [DesiredVMState], observations: [ObservedPortMembershipState]) {
        let blocked = Set(
            observations.compactMap { row -> String? in
                guard row.status == .error, row.optionalFailureClassification == .blocked,
                    !row.hasLastError || row.lastError == "logical switch port \(row.portName) does not exist yet"
                else { return nil }
                return row.interfaceID
            })
        awaitingAttachment.removeAll(keepingCapacity: true)
        guard !blocked.isEmpty else {
            refreshed.removeAll()
            return
        }
        for vm in vms {
            for nic in vm.spec.networks.values
            where nic.hasInterfaceID && blocked.contains(nic.interfaceID) {
                awaitingAttachment.insert(
                    PendingPort(vmID: vm.vmID, generation: vm.generation, interfaceID: nic.interfaceID))
            }
        }
        refreshed.formIntersection(awaitingAttachment)
    }

    /// A locally applied NIC can change OVN without changing the server's
    /// ETag. Interrupt only the conditional wait and let the ordinary poll
    /// loop fetch fresh, session-authorized intent. One request covers all
    /// newly evidenced ports, even if the next pass remains blocked.
    public func refreshAppliedMemberships(_ vms: [ObservedVMState]) {
        guard !awaitingAttachment.isEmpty else { return }
        for vm in vms where vm.hasAppliedNetworkInterfaceIds && vm.optionalFailedGeneration != vm.observedGeneration {
            for id in vm.appliedNetworkInterfaceIds.values {
                let key = PendingPort(vmID: vm.vmID, generation: vm.observedGeneration, interfaceID: id)
                guard awaitingAttachment.contains(key), refreshed.insert(key).inserted else { continue }
                fullRefreshRequested = true
                conditionalFetch?.cancel()
            }
        }
    }

    /// Advances only after a request without a validator receives and decodes
    /// a full desired-state payload. Internal visibility lets focused tests
    /// assert the backstop clock directly.
    private(set) var lastSuccessfulFullRefetchAt: PollClock.Instant?
    private var backoff: Duration
    /// The current streak of unusable responses, unbroken by interleaved
    /// transport errors. Decides which occurrence logs at `error`; reset only
    /// with the backoff, by a usable response.
    private var consecutiveUnusableResponses = 0
    private var task: Task<Void, Never>?

    /// Counters for tests and for the agent's own diagnostics.
    public private(set) var deliveredSyncs = 0
    public private(set) var notModifiedResponses = 0
    /// Fetches that completed but returned something the loop could not act
    /// on: an undecodable payload, a wrong message type, an unconditional
    /// `304`, an unexpected status. A sustained nonzero rate here means this
    /// agent is not converging on anything at all — and because the trigger
    /// is usually the control plane's output, neither is anyone else.
    public private(set) var unusableResponses = 0

    /// `onUnchanged` runs when the control plane confirms that the last sync
    /// delivered still holds.
    public init(
        fetch: @escaping Fetcher,
        deliver: @escaping Deliver,
        onUnchanged: @escaping @Sendable () async -> Void = {},
        logger: Logger,
        fullRefetchInterval: Duration = DesiredStatePoller.defaultFullRefetchInterval,
        protocolAgreement: Strato_Agent_V1_ProtocolAgreement? = nil,
        clock: PollClock = ContinuousClock(),
        randomUnit: @escaping @Sendable () -> Double = { Double.random(in: 0...1) }
    ) {
        self.fetch = fetch
        self.deliver = deliver
        self.onUnchanged = onUnchanged
        self.logger = logger
        self.protocolAgreement = protocolAgreement
        let interval = min(max(.seconds(1), fullRefetchInterval), Self.defaultFullRefetchInterval)
        self.fullRefetchInterval = interval
        self.currentFullRefetchInterval = interval
        self.randomUnit = randomUnit
        self.clock = clock
        self.backoff = Self.initialBackoff
    }

    /// Start polling. Idempotent: a second call while running is a no-op, so a
    /// reconnect that re-runs registration cannot end up with two loops racing
    /// each other's ETag.
    public func start() {
        guard task == nil else { return }
        task = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.runOnce()
            }
        }
    }

    /// Stop polling and wait for the in-flight attempt to unwind, so a caller
    /// tearing down the agent doesn't leave a request holding a connection.
    public func stop() async {
        guard let task else { return }
        self.task = nil
        task.cancel()
        await task.value
    }

    public var isRunning: Bool { task != nil }

    /// One fetch/deliver/back-off cycle. Internal rather than private so tests
    /// can step the loop deterministically instead of racing `start()`.
    func runOnce() async {
        let attemptStart = clock.now
        // Nil on the very first pass: an agent that has just (re)registered has
        // no ETag worth trusting anyway, and starting from a full payload means
        // the loop's first act is always to establish ground truth.
        let fullRefetchDue =
            lastSuccessfulFullRefetchAt.map { $0.duration(to: attemptStart) >= currentFullRefetchInterval } ?? true
        // A failed decode drops the ETag. Even before the interval elapses the
        // next request is therefore unconditional, and a valid response to it
        // must advance the full-refetch clock.
        let ifNoneMatch = fullRefetchDue || fullRefreshRequested ? nil : lastETag
        if fullRefreshRequested {
            // A failed forced fetch must retry unconditionally after backoff.
            lastETag = nil
            fullRefreshRequested = false
        }
        let unconditional = ifNoneMatch == nil

        let response: DesiredStatePollResponse
        do {
            if let ifNoneMatch {
                let request = Task { [fetch] in try await fetch(ifNoneMatch) }
                conditionalFetch = request
                defer { conditionalFetch = nil }
                response = try await withTaskCancellationHandler {
                    try await request.value
                } onCancel: {
                    request.cancel()
                }
                // Cancellation can race with a successful HTTP response.
                guard !fullRefreshRequested, !Task.isCancelled else { return }
            } else {
                response = try await fetch(nil)
            }
        } catch {
            if Task.isCancelled || (!unconditional && fullRefreshRequested) { return }
            await backOff(after: .transport(error))
            return
        }

        switch response.status {
        case 200:
            if let failure = await handlePayload(response.body) {
                // Staying conditional after failing to apply a payload would
                // mean never being told again: the control plane believes it
                // has already delivered. Dropping the ETag is what makes the
                // retry a full fetch — and exactly why the retry must be
                // paced, because an unconditional request is never parked and
                // always costs the control plane a complete assembly.
                lastETag = nil
                await backOff(after: .unusable(failure))
            } else {
                lastETag = response.etag
                // Recorded only after validating the full payload, so a
                // transport failure, unexpected status, malformed body, or
                // wrong message type cannot consume the interval.
                if unconditional {
                    lastSuccessfulFullRefetchAt = clock.now
                    // Sample once per successful full fetch. Failures and conditional
                    // responses must not move a due unconditional request into the future.
                    currentFullRefetchInterval = max(.seconds(1), jittered(fullRefetchInterval))
                }
                noteUsableResponse()
            }
        case 304 where unconditional:
            // The control plane answered a request that carried no validator
            // with "not modified", which is not an answer to the question
            // asked. Keep the old ETag out of it so the next conditional
            // fetch cannot compound the confusion — and back off, because
            // whatever answered this way (an intermediary answering from a
            // cache, a control-plane bug on the unconditional path) will
            // answer an immediate retry the same way.
            lastETag = nil
            await backOff(after: .unusable("a 304 answered an unconditional request"))
        case 304:
            notModifiedResponses += 1
            // Nothing changed: this is the loop's idle state, not a failure.
            noteUsableResponse()
            await onUnchanged()
            // Normally the poll spent the server's hold window suspended and
            // the re-poll is effectively immediate; a suspiciously fast
            // answer is floored instead. Delivered `200`s are deliberately
            // exempt from the floor — a burst of real changes should
            // converge at full speed.
            await enforceConditionalPollFloor(since: attemptStart)
        default:
            await backOff(after: .unusable("unexpected status \(response.status)"))
        }
    }

    /// Decode and deliver one `200` body. Returns nil on success, or a
    /// description of why the response was unusable, for `backOff`'s log line.
    private func handlePayload(_ body: Data) async -> String? {
        do {
            let envelope = try WireProtocol.decodeEnvelope(body)
            guard envelope.type == .desiredState else {
                return "unexpected message type '\(envelope.type.rawValue)'"
            }
            if let protocolAgreement {
                try AgentProtocolCompatibility.require(
                    envelope.requirements, agreement: protocolAgreement,
                    offered: AgentProtocolCompatibility.localOffer)
            } else if !envelope.requiredCapabilities.isEmpty {
                // Standalone pollers have no negotiated optional capabilities.
                throw AgentProtocolCompatibility.Failure.unsupportedCapability
            }
            deliveredSyncs += 1
            await deliver(envelope)
            return nil
        } catch {
            // A payload we cannot decode is not retryable by re-fetching the
            // same bytes — and yet the retry *will* fetch equivalent bytes,
            // because the dropped ETag makes it unconditional. What actually
            // breaks the loop is a control-plane fix or the next change to
            // desired state, so the backoff's job is to make the wait cheap.
            return "invalid Protobuf desired-state payload"
        }
    }

    /// Why one poll attempt produced nothing the loop could act on.
    private enum PollFailure {
        /// The fetch itself threw: connection refused, timeout, TLS failure.
        case transport(any Error)
        /// The fetch completed and the response was unusable. Distinct from
        /// `transport` because these are properties of the control plane's
        /// *output* rather than of one host's network path — when one fires
        /// it usually fires for the whole site at once, which is why the
        /// first occurrence logs at `error` and why pacing the retry matters
        /// most here.
        case unusable(String)
    }

    /// Sleep out the current backoff, then double it toward the ceiling.
    /// Both failure shapes share the one schedule so a failing control plane
    /// produces a single recognizable cadence rather than two.
    private func backOff(after failure: PollFailure) async {
        let delay = jittered(backoff)
        switch failure {
        case .transport(let error):
            logger.warning(
                "Desired-state poll failed; retrying",
                metadata: [
                    "error": .string("\(error)"),
                    "retryIn": .stringConvertible(delay),
                ])
        case .unusable(let reason):
            unusableResponses += 1
            consecutiveUnusableResponses += 1
            // The first occurrence in a streak is the page. Repeats are
            // already paced to the backoff cadence, and demoting them keeps a
            // long control-plane outage from flooding error-level alerting —
            // the fix must not relocate the hot loop into the log pipeline.
            let level: Logger.Level = consecutiveUnusableResponses == 1 ? .error : .warning
            logger.log(
                level: level,
                "Desired-state poll returned an unusable response; backing off",
                metadata: [
                    "reason": .string(reason),
                    "consecutive": .stringConvertible(consecutiveUnusableResponses),
                    "retryIn": .stringConvertible(delay),
                ])
        }
        try? await clock.sleep(until: clock.now.advanced(by: delay), tolerance: nil)
        backoff = min(backoff * 2, Self.maximumBackoff)
    }

    /// Downward-only 20% jitter preserves the retry ceiling and refetch backstop.
    /// The injected source is clamped so even a faulty source cannot widen bounds.
    private func jittered(_ ceiling: Duration) -> Duration {
        let sample = randomUnit()
        let unit = sample.isFinite ? min(1, max(0, sample)) : 1
        let floor = ceiling - ceiling / 5
        return min(ceiling, max(floor, floor + (ceiling - floor) * unit))
    }

    /// A usable response — a delivered `200`, or a `304` answering a
    /// conditional request — is the only thing that resets the backoff.
    /// Resetting on any *completed* round trip (as this loop once did, before
    /// the status was even examined) let a failure alternating between a
    /// transport error and an unusable `200` retry at the initial backoff
    /// forever.
    private func noteUsableResponse() {
        backoff = Self.initialBackoff
        consecutiveUnusableResponses = 0
    }

    /// Sleep out whatever remains of `minimumConditionalPollInterval` since
    /// the attempt began. See that constant for why.
    private func enforceConditionalPollFloor(since attemptStart: PollClock.Instant) async {
        guard attemptStart.duration(to: clock.now) < Self.minimumConditionalPollInterval else { return }
        try? await clock.sleep(
            until: attemptStart.advanced(by: Self.minimumConditionalPollInterval), tolerance: nil)
    }
}
