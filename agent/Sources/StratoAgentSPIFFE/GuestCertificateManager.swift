import Crypto
import Foundation
import Logging
import NIOConcurrencyHelpers
import SPIFFEKit
import StratoShared
import X509

/// Obtains and renews the certificates of the guests on this host (STR-168).
///
/// `reconcile` is told, on every sync, what the control plane wants, and each
/// guest with certificates turned on has one task that keeps it supplied. So
/// nothing has to survive a restart: the next sync starts the tasks again, with
/// new keys. Private keys exist only in this process's memory, in the credential
/// that was last published.
public actor GuestCertificateManager: GuestCredentialSource {
    /// What the control plane wants for one guest.
    public struct Assignment: Sendable, Equatable {
        public let identity: SPIFFEIdentity
        public let placementGeneration: Int64

        public init(identity: SPIFFEIdentity, placementGeneration: Int64) {
            self.identity = identity
            self.placementGeneration = placementGeneration
        }
    }

    /// What one desired state says about one guest.
    public struct Desired: Sendable, Equatable {
        public enum Certificate: Sendable, Equatable {
            case assigned(Assignment)
            /// The guest stays, without a certificate.
            case off
            /// The guest is to be deleted, or is already gone.
            case guestRemoved
        }

        /// The guest's desired-state generation.
        public let generation: Int64
        public let certificate: Certificate

        public init(generation: Int64, certificate: Certificate) {
            self.generation = generation
            self.certificate = certificate
        }
    }

    /// The control plane says that this host must not hold a certificate for the
    /// guest now. Anything else an issuer throws leaves the guest its last one.
    public struct Withdrawn: Error, Equatable {
        public let reason: GuestIdentityWithheldReason

        public init(reason: GuestIdentityWithheldReason) { self.reason = reason }

        /// Nil for the answers that are worth keeping the certificate for.
        public init?(status: Int) {
            switch status {
            case 403: reason = .disabled
            case 404, 409: reason = .notPlaced
            default: return nil
            }
        }
    }

    /// The control plane answered that it can't issue one now.
    public struct Unavailable: Error, CustomStringConvertible {
        public let description: String

        public init(_ description: String) { self.description = description }
    }

    /// The control plane sent something that isn't a certificate response.
    public struct Unreadable: Error, CustomStringConvertible {
        public let description: String

        public init(_ description: String) { self.description = description }
    }

    public typealias Issuer =
        @Sendable (GuestWorkload, GuestCertificateRequest) async throws -> GuestCertificateResponse

    public struct Timing: Sendable {
        public var firstRetry: Duration = .seconds(1)
        public var longestRetry: Duration = .seconds(300)
        /// Factors that spread guests out, for retries and renewals alike.
        public var jitter: ClosedRange<Double> = 0.8...1.2
        public var sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }

        public init() {}
    }

    private struct Record {
        let assignment: Assignment
        /// Tells the current task from one that it replaced.
        var token: UInt64 = 0
        var task: Task<Void, Never>?
        var credential: GuestCredential?
        var obtainedAt = Date.distantPast
        /// Whether the control plane's last word was no.
        var isRefused = false
        /// The first failure since the last certificate.
        var failingSince: Date?
        /// Whether the last sync named the guest.
        var isListed = true
    }

    /// The newest that was heard about a guest. Kept after the guest is gone,
    /// like the reconciler's own generations, so that a late snapshot can't bring
    /// it back.
    private struct Seen {
        var generation: Int64
        var placementGeneration: Int64
    }

    /// Outside the actor, because `states(for:)` has to answer at once.
    private struct Board {
        var states: [GuestWorkload: GuestCredentialState] = [:]
        var subscribers: [GuestWorkload: [UInt64: AsyncStream<GuestCredentialState>.Continuation]] = [:]
        var nextSubscriber: UInt64 = 0
        var isShutDown = false
    }

    private nonisolated let board = NIOLockedValueBox(Board())
    private let issuer: Issuer
    private let timing: Timing
    private let meter: GuestIdentityMeter
    private let logger: Logger
    private var records: [GuestWorkload: Record] = [:]
    private var seen: [GuestWorkload: Seen] = [:]
    private var nextToken: UInt64 = 0
    private var freeRequests: Int
    private var waitingForRequest: [CheckedContinuation<Void, Never>] = []
    private var isShutDown = false

    /// - Parameter concurrentRequests: How many guests may be asking at the same
    ///   time, for a restart on a host with hundreds of them.
    public init(
        concurrentRequests: Int = 8, timing: Timing = Timing(), meter: GuestIdentityMeter,
        logger: Logger, issuer: @escaping Issuer
    ) {
        self.freeRequests = concurrentRequests
        self.timing = timing
        self.meter = meter
        self.logger = logger
        self.issuer = issuer
    }

    // MARK: - Desired state

    /// Converge on what a sync says about the guests it names.
    ///
    /// An older snapshot can arrive after a newer one, so what it says about a
    /// guest is ignored if something newer is known. A guest that a sync leaves
    /// out may still belong here, for example because the control plane could not
    /// put its entry together. It keeps its certificate, and the control plane is
    /// asked right away: only a refusal withdraws it.
    public func reconcile(_ guests: [GuestWorkload: Desired]) {
        guard !isShutDown else { return }
        for (guest, record) in records where record.isListed && guests[guest] == nil {
            records[guest]?.isListed = false
            maintain(guest)
        }
        for (guest, desired) in guests {
            var newest = seen[guest] ?? Seen(generation: .min, placementGeneration: .min)
            guard desired.generation >= newest.generation else { continue }
            newest.generation = desired.generation
            if case .assigned(let assignment) = desired.certificate {
                guard assignment.placementGeneration >= newest.placementGeneration else { continue }
                newest.placementGeneration = assignment.placementGeneration
            }
            seen[guest] = newest
            records[guest]?.isListed = true

            switch desired.certificate {
            case .guestRemoved:
                if records[guest] != nil { withdraw(guest, reason: .notPlaced) }
            case .off:
                if records[guest] != nil { withdraw(guest, reason: .disabled) }
            case .assigned(let assignment):
                // A new placement or name starts over, with a new key.
                guard records[guest]?.assignment != assignment else { continue }
                records[guest]?.task?.cancel()
                show(.issuing, for: guest)
                records[guest] = Record(assignment: assignment)
                maintain(guest)
            }
        }
    }

    /// Ask for the guest's certificate now, and keep renewing it.
    private func maintain(_ guest: GuestWorkload) {
        guard let record = records[guest] else { return }
        record.task?.cancel()
        nextToken += 1
        let token = nextToken
        records[guest]?.token = token
        records[guest]?.task = Task { [weak self] in
            await self?.maintain(guest, record.assignment, from: record.credential, token: token)
        }
    }

    public func shutdown() async {
        isShutDown = true
        let tasks = records.values.compactMap(\.task)
        records = [:]
        for task in tasks { task.cancel() }
        let subscribers = board.withLockedValue { board in
            defer { board = Board(isShutDown: true) }
            return board.subscribers.values.flatMap(\.values)
        }
        for subscriber in subscribers { subscriber.finish() }
        for task in tasks { await task.value }
    }

    private func withdraw(_ guest: GuestWorkload, reason: GuestIdentityWithheldReason) {
        records.removeValue(forKey: guest)?.task?.cancel()
        show(.withheld(reason), for: guest)
        board.withLockedValue { $0.states[guest] = nil }
    }

    // MARK: - GuestCredentialSource

    /// The stream stays open when a guest goes away, since a later sync can bring
    /// it back. It ends when the subscriber or this manager stops.
    public nonisolated func states(for guest: GuestWorkload) -> AsyncStream<GuestCredentialState> {
        let (stream, continuation) = AsyncStream<GuestCredentialState>.makeStream(
            bufferingPolicy: .bufferingNewest(1))
        let id = board.withLockedValue { board -> UInt64? in
            guard !board.isShutDown else { return nil }
            board.nextSubscriber += 1
            board.subscribers[guest, default: [:]][board.nextSubscriber] = continuation
            continuation.yield(board.states[guest] ?? .withheld(.disabled))
            return board.nextSubscriber
        }
        guard let id else {
            continuation.finish()
            return stream
        }
        continuation.onTermination = { [board] _ in
            board.withLockedValue { board in
                board.subscribers[guest]?[id] = nil
                if board.subscribers[guest]?.isEmpty == true { board.subscribers[guest] = nil }
            }
        }
        return stream
    }

    /// Yields inside the lock, so that every subscriber sees changes in order.
    private func show(_ state: GuestCredentialState, for guest: GuestWorkload) {
        board.withLockedValue { board in
            board.states[guest] = state
            for subscriber in (board.subscribers[guest] ?? [:]).values { subscriber.yield(state) }
        }
    }

    /// `show`, unless the guest's record has been replaced since.
    private func publish(_ state: GuestCredentialState, for guest: GuestWorkload, token: UInt64) {
        guard records[guest]?.token == token else { return }
        switch state {
        case .issued(let credential):
            records[guest]?.credential = credential
            records[guest]?.obtainedAt = Date()
            records[guest]?.isRefused = false
            records[guest]?.failingSince = nil
        case .issuing:
            records[guest]?.credential = nil
            records[guest]?.isRefused = false
        case .withheld:
            records[guest]?.credential = nil
            records[guest]?.isRefused = true
        }
        show(state, for: guest)
    }

    private func noteFailure(of guest: GuestWorkload, token: UInt64) {
        guard let record = records[guest], record.token == token, record.failingSince == nil else { return }
        records[guest]?.failingSince = Date()
    }

    /// How the guests that should have certificates are doing. Answers from
    /// memory, since the heartbeat waits for it.
    public func health(at now: Date = Date()) -> GuestIdentityHealth? {
        meter.health(
            of: records.map { guest, record in
                .init(
                    workload: guest,
                    credential: record.credential.map {
                        ($0.notAfter, record.obtainedAt, $0.identity.trustDomain, $0.bundleSequence)
                    },
                    isRefused: record.isRefused, failingSince: record.failingSince)
            }, at: now)
    }

    // MARK: - One guest

    private func maintain(
        _ guest: GuestWorkload, _ assignment: Assignment, from held: GuestCredential?, token: UInt64
    ) async {
        var logger = logger
        logger[metadataKey: "strato.\(guest.kind.rawValue).id"] = .string(guest.id.uuidString)
        logger[metadataKey: "spiffeId"] = .string(assignment.identity.uri)
        var current = held
        var retry = timing.firstRetry
        var lastFailure: String?

        while !Task.isCancelled {
            var pause: Duration
            do {
                let credential = try await obtain(guest, assignment, current == nil ? .issue : .renew)
                guard !Task.isCancelled else { return }
                publish(.issued(credential), for: guest, token: token)
                logger.info(
                    current == nil ? "Obtained a guest certificate" : "Renewed a guest certificate",
                    metadata: [
                        "expiresAt": .string(credential.notAfter.ISO8601Format()),
                        "bundleSequence": .stringConvertible(credential.bundleSequence),
                    ])
                current = credential
                retry = timing.firstRetry
                lastFailure = nil
                // Half of it left: time to ride out an outage of the signer.
                pause = .seconds(max(1, credential.notAfter.timeIntervalSinceNow / 2)) * jitter()
            } catch {
                guard !Task.isCancelled else { return }
                if let withdrawn = error as? Withdrawn {
                    // No sync names the guest any more, so this settles it.
                    if let record = records[guest], record.token == token, !record.isListed {
                        logger.info(
                            "Withdrew the certificate of a guest that left this host",
                            metadata: ["reason": .string(withdrawn.reason.rawValue)])
                        withdraw(guest, reason: withdrawn.reason)
                        return
                    }
                    current = nil
                    publish(.withheld(withdrawn.reason), for: guest, token: token)
                }
                noteFailure(of: guest, token: token)
                let failure = String(describing: error)
                logger.log(
                    level: failure == lastFailure ? .debug : .warning, "Could not obtain a guest certificate",
                    metadata: [
                        "error": .string(failure),
                        "servingUntil": .string(current?.notAfter.ISO8601Format() ?? "nothing served"),
                    ])
                lastFailure = failure
                pause = retry * jitter()
                retry = min(retry * 2, timing.longestRetry)
            }

            // While renewal fails, the last certificate is served until it
            // expires, so wake up for that too.
            if let held = current {
                let left = held.notAfter.timeIntervalSinceNow
                if left <= 0 {
                    current = nil
                    publish(.issuing, for: guest, token: token)
                } else {
                    pause = min(pause, .seconds(left))
                }
            }
            do { try await timing.sleep(pause) } catch { return }
        }
    }

    private func jitter() -> Double { Double.random(in: timing.jitter) }

    /// Ask with a new key, and take the answer only if it is a certificate for
    /// that key, under the name and placement that the control plane assigned.
    private func obtain(
        _ guest: GuestWorkload, _ assignment: Assignment, _ operation: GuestIdentityMeter.Operation
    ) async throws -> GuestCredential {
        await waitForRequest()
        defer { endRequest() }
        try Task.checkCancellation()

        let key = P256.Signing.PrivateKey()
        let request = try CertificateSigningRequest(
            version: .v1, subject: DistinguishedName(), privateKey: Certificate.PrivateKey(key),
            attributes: .init())
        let body = GuestCertificateRequest(
            placementGeneration: assignment.placementGeneration,
            certificateSigningRequest: Data(try request.serializeAsPEM().derBytes))

        let started = ContinuousClock.now
        var outcome = GuestIdentityMeter.RequestOutcome.unreachable
        // A request that was cut short says nothing about the control plane.
        defer {
            if !Task.isCancelled {
                meter.request(operation, for: guest, ended: outcome, after: .now - started)
            }
        }
        let answer: GuestCertificateResponse
        do {
            answer = try await issuer(guest, body)
        } catch {
            if error is Withdrawn { outcome = .refused }
            if error is Unavailable { outcome = .unavailable }
            if error is Unreadable { outcome = .rejected }
            throw error
        }
        outcome = .rejected
        let credential = try accept(answer, key: key, for: guest, assignment)
        outcome = .issued
        return credential
    }

    private func accept(
        _ answer: GuestCertificateResponse, key: P256.Signing.PrivateKey, for guest: GuestWorkload,
        _ assignment: Assignment
    ) throws -> GuestCredential {
        guard answer.placementGeneration == assignment.placementGeneration else {
            throw GuestCertificateRejected.otherPlacement(answer.placementGeneration)
        }
        guard answer.spiffeId == assignment.identity.uri else {
            throw GuestCertificateRejected.otherName(answer.spiffeId)
        }
        let credential = try GuestCredential(
            identity: assignment.identity,
            certificateChain: answer.certificateChain.map { [UInt8]($0) },
            privateKey: [UInt8](key.derRepresentation),
            bundle: answer.trustBundle.map { [UInt8]($0) },
            bundleSequence: UInt64(clamping: answer.bundleSequence))
        guard credential.belongs(to: guest) else {
            throw GuestCertificateRejected.otherName(assignment.identity.uri)
        }
        try credential.checkChain()
        return credential
    }

    private func waitForRequest() async {
        if freeRequests > 0 {
            freeRequests -= 1
        } else {
            await withCheckedContinuation { waitingForRequest.append($0) }
        }
    }

    private func endRequest() {
        if waitingForRequest.isEmpty {
            freeRequests += 1
        } else {
            waitingForRequest.removeFirst().resume()
        }
    }
}

/// Why an answer that arrived was not used.
public enum GuestCertificateRejected: Error, Equatable {
    case otherPlacement(Int64)
    case otherName(String)
    case expired
    case notSignedByBundle
}

extension GuestCredential {
    /// Follow the chain from the leaf to a root in the bundle.
    ///
    /// Done here because swift-certificates' ready-made policy refuses a
    /// critical alternative name, which a certificate without a subject must
    /// have (RFC 5280, section 4.2.1.6). Those are the ones guests get.
    func checkChain(at now: Date = Date()) throws {
        let chain = try certificateChain.map { try Certificate(derEncoded: $0) }
        let roots = try bundle.map { try Certificate(derEncoded: $0) }
        guard chain.allSatisfy({ $0.notValidAfter > now }) else { throw GuestCertificateRejected.expired }

        func signed(_ certificate: Certificate, by issuer: Certificate) -> Bool {
            guard case .isCertificateAuthority? = try? issuer.extensions.basicConstraints else { return false }
            return certificate.issuer == issuer.subject
                && issuer.publicKey.isValidSignature(certificate.signature, for: certificate)
        }
        for (certificate, issuer) in zip(chain, chain.dropFirst()) where !signed(certificate, by: issuer) {
            throw GuestCertificateRejected.notSignedByBundle
        }
        // An issuer may send the root as the last element.
        guard let last = chain.last,
            roots.contains(where: { $0.notValidAfter > now && ($0 == last || signed(last, by: $0)) }),
            chain.count > 1 || !roots.contains(last)
        else { throw GuestCertificateRejected.notSignedByBundle }
    }
}
