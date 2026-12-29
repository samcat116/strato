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

    /// How often accounts are checked that nobody wants changed.
    static let accountInterval: Duration = .seconds(600)

    typealias TransportFactory = @Sendable (DesiredObjectStorage) throws -> any ObjectGatewayTransport

    private let makeTransport: TransportFactory
    let now: @Sendable () -> ContinuousClock.Instant
    private let onChange: @Sendable () async -> Void
    private let logger: Logger

    private var desired: DesiredObjectStorage?
    private var syncedAt: ContinuousClock.Instant?
    private var lastLook: ContinuousClock.Instant?
    /// The accounts that the gateway has as wanted, and since when.
    private var realized: [String: (account: DesiredObjectAccount, at: ContinuousClock.Instant)] = [:]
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

    /// Called on every sync, with the time it arrived. Other parts of it may have
    /// taken long since, and nothing starts on orders that are too old by now. A
    /// gateway that doesn't answer takes a while to give up on, so the work goes on
    /// in the background.
    public func apply(_ desired: DesiredObjectStorage?, heardAt time: ContinuousClock.Instant) {
        syncedAt = max(syncedAt ?? time, time)
        if self.desired != desired {
            if self.desired.map(Self.settings) != desired.map(Self.settings) {
                // They were about other settings.
                result = nil
                realized = [:]
            }
            self.desired = desired
            lastLook = nil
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

    private static func settings(_ desired: DesiredObjectStorage) -> DesiredObjectStorage {
        var settings = desired
        settings.clearAccounts()
        settings.clearClusterID()
        return settings
    }

    /// Whether the agent may still change anything for `settings`.
    private func isCurrent(_ settings: DesiredObjectStorage) -> Bool {
        guard let syncedAt else { return false }
        return desired == settings && now() < syncedAt + Self.lease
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
                transport: transport,
                mayChange: { [weak self] in await self?.isCurrent(settings) ?? false })
            let outcome: Result<ObservedObjectStorage, any Error>
            do { outcome = .success(try await manage(settings, client)) } catch { outcome = .failure(error) }
            await transport.close()
            return try outcome.get()
        } catch {
            return ObservedObjectStorage(
                gatewayId: settings.gatewayID, generation: settings.generation, lastError: "\(error)")
        }
    }

    private func manage(
        _ settings: DesiredObjectStorage, _ client: ObjectGatewayClient
    ) async throws -> ObservedObjectStorage {
        let release = try await client.check()
        let cluster = try await client.clusterID()
        // Accounts wait until the control plane knows which cluster they are on. The
        // address may lead to another one by the time that it hears of them.
        guard let expected = settings.optionalClusterID else {
            return ObservedObjectStorage(
                gatewayId: settings.gatewayID, generation: settings.generation, release: release, clusterId: cluster)
        }
        guard expected == cluster else { throw ObjectGatewayError.otherCluster(cluster) }
        var accounts: [ObservedObjectAccount] = []
        accounts: for account in settings.accounts.values {
            // Other orders go first, and without orders another agent may be at it.
            guard isCurrent(settings) else { break accounts }
            var problem: String?
            let last = realized[account.accountID]
            if last?.account != account || last.map({ now() >= $0.at + Self.accountInterval }) ?? true {
                realized[account.accountID] = nil
                do {
                    try await client.realize(account)
                    if desired == settings { realized[account.accountID] = (account, now()) }
                } catch ObjectGatewayError.superseded {
                    break accounts
                } catch {
                    problem = "\(error)"
                }
            }
            accounts.append(
                ObservedObjectAccount(
                    accountId: account.accountID, generation: account.generation, lastError: problem))
        }
        return ObservedObjectStorage(
            gatewayId: settings.gatewayID, generation: settings.generation, release: release, clusterId: cluster,
            accounts: accounts)
    }
}
