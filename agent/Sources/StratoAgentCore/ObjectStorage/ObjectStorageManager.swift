import Foundation
import Logging
import StratoShared

/// Manages the S3 gateway of the agent's site, when the control plane has
/// picked this agent for it (ADR 0014).
///
/// It talks to a Ceph Object Gateway over HTTP alone, so the host needs no Ceph
/// software and may run any operating system.
public actor ObjectStorageManager {
    static let interval: Duration = .seconds(60)

    /// How long a sync entitles this agent to work on the gateway. The control
    /// plane hands the gateway to another agent once this one has been silent for
    /// five minutes, so by then this one must have stopped.
    static let lease: Duration = .seconds(240)

    typealias TransportFactory = @Sendable (DesiredObjectStorage) throws -> any ObjectGatewayTransport

    private let makeTransport: TransportFactory
    private let now: @Sendable () -> ContinuousClock.Instant
    private let onChange: @Sendable () async -> Void
    private let logger: Logger

    private var desired: DesiredObjectStorage?
    private var syncedAt: ContinuousClock.Instant?
    private var lastLook: ContinuousClock.Instant?
    private var work: Task<Void, Never>?
    private var followUp: Task<Void, Never>?
    private var result: (observed: ObservedObjectStorage, at: ContinuousClock.Instant)?

    /// What the last look found. Reports go out more often than looks and count as
    /// news, so it ends when the looks do.
    public var observed: ObservedObjectStorage? {
        result.flatMap { now() < $0.at + Self.lease ? $0.observed : nil }
    }

    /// `onChange` runs when there is something new to report.
    public init(logger: Logger, onChange: @escaping @Sendable () async -> Void) {
        self.init(
            makeTransport: { try HTTPObjectGatewayTransport(caCertificates: $0.optionalCaCertificates) },
            now: { ContinuousClock.now }, logger: logger, onChange: onChange)
    }

    init(
        makeTransport: @escaping TransportFactory, now: @escaping @Sendable () -> ContinuousClock.Instant,
        logger: Logger, onChange: @escaping @Sendable () async -> Void = {}
    ) {
        self.makeTransport = makeTransport
        self.now = now
        self.logger = logger
        self.onChange = onChange
    }

    /// Called on every sync. A gateway that doesn't answer takes a while to give
    /// up on, so the work goes on in the background.
    public func apply(_ desired: DesiredObjectStorage?) {
        syncedAt = now()
        if self.desired != desired {
            self.desired = desired
            lastLook = nil
            // It was about other settings.
            result = nil
        }
        startIfDue()
    }

    /// The control plane said at `time` that what it wants hasn't changed. Most
    /// polls end like that, and count as much as a sync does.
    public func renew(at time: ContinuousClock.Instant) {
        guard let syncedAt, syncedAt < time else { return }
        self.syncedAt = time
        startIfDue()
    }

    /// Ends the work, for good.
    public func stop() async {
        desired = nil
        followUp?.cancel()
        work?.cancel()
        await work?.value
    }

    func settle() async { await work?.value }

    private func startIfDue() {
        guard let desired, work == nil, let syncedAt, now() < syncedAt + Self.lease,
            lastLook.map({ now() >= $0 + Self.interval }) ?? true
        else { return }
        lastLook = now()
        work = Task { await self.run(desired) }
    }

    private func run(_ settings: DesiredObjectStorage) async {
        let found = await look(at: settings)
        work = nil
        // Another gateway, or none, may be wanted by now.
        if desired == settings {
            let before = observed
            result = (found, now())
            if found.hasLastError, before?.optionalLastError != found.lastError {
                logger.warning("The site's object storage gateway can't be used: \(found.lastError)")
            }
            if before != found { await onChange() }
        }
        startIfDue()
        guard followUp == nil, desired != nil else { return }
        // Syncs come only when something changed, so the next look needs its own
        // timer.
        followUp = Task { [weak self] in
            try? await Task.sleep(for: Self.interval)
            await self?.followUpNow()
        }
    }

    func followUpNow() {
        followUp = nil
        startIfDue()
    }

    private func look(at settings: DesiredObjectStorage) async -> ObservedObjectStorage {
        do {
            let transport = try makeTransport(settings)
            let client = ObjectGatewayClient(
                endpoint: settings.endpoint, adminEndpoint: settings.adminEndpoint,
                administrator: S3Credentials(accessKey: settings.accessKey, secretKey: settings.secretKey),
                transport: transport)
            let outcome: Result<String?, any Error>
            do { outcome = .success(try await client.check()) } catch { outcome = .failure(error) }
            await transport.close()
            return ObservedObjectStorage(
                gatewayId: settings.gatewayID, generation: settings.generation, release: try outcome.get())
        } catch {
            return ObservedObjectStorage(
                gatewayId: settings.gatewayID, generation: settings.generation, lastError: "\(error)")
        }
    }
}
