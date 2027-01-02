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

    /// How often accounts, buckets and keys are checked that nobody wants changed.
    static let accountInterval: Duration = .seconds(600)

    /// How often to ask how much is in an account.
    static let usageInterval: Duration = .seconds(300)

    /// How long emptying buckets may take before everything else has its turn.
    static let emptyingTime: Duration = .seconds(20)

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
    private var realizedBuckets: [String: (bucket: DesiredObjectBucket, at: ContinuousClock.Instant)] = [:]
    private var realizedKeys: [String: (key: DesiredObjectKey, at: ContinuousClock.Instant)] = [:]
    private var realizedRoles: [String: (role: DesiredObjectRole, at: ContinuousClock.Instant)] = [:]
    /// A role can lose its identity without changing its ID.
    private var tidiedRoles: [String: (roleNames: [String], issuers: Set<String>, at: ContinuousClock.Instant)] = [:]
    /// Since when the gateway is known to give out temporary credentials.
    private var temporaryCredentialsAt: ContinuousClock.Instant?
    private var emptying: [String: Emptying] = [:]
    /// What was last found in each account.
    private var measured: [String: (usage: ObjectGatewayClient.Usage?, at: ContinuousClock.Instant)] = [:]
    /// The users that look after the accounts' buckets, for one look.
    private var managers: [String: S3Credentials] = [:]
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
                realizedBuckets = [:]
                realizedKeys = [:]
                realizedRoles = [:]
                tidiedRoles = [:]
                temporaryCredentialsAt = nil
                emptying = [:]
                measured = [:]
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
                transport: transport, managesServiceRoles: settings.managesServiceRoles,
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
        let deadline = now() + Self.emptyingTime
        managers = [:]
        defer { managers = [:] }
        var accounts: [ObservedObjectAccount] = []
        accounts: for wanted in settings.accounts.values {
            var account = wanted
            account.clearBuckets()
            account.clearKeys()
            account.clearRoles()
            // Other orders go first, and without orders another agent may be at it.
            guard isCurrent(settings) else { break accounts }
            var keys: [ObservedObjectKey] = []
            // The gateway keeps an account that has users, which its keys are.
            if account.isDeleted {
                keys = await manage(wanted.keys.values, in: account, settings, client)
            }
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
            var buckets: [ObservedObjectBucket] = []
            var roles: [ObservedObjectRole] = []
            if problem == nil, !account.isDeleted {
                (buckets, keys, roles) = await manage(wanted, account, settings, client, until: deadline)
            }
            let usage = account.isDeleted ? nil : await usage(of: account, client)
            if let usage {
                let names = Dictionary(uniqueKeysWithValues: wanted.buckets.values.map { ($0.bucketID, $0.name) })
                for index in buckets.indices {
                    guard let found = names[buckets[index].bucketID].flatMap({ usage.buckets[$0] }) else { continue }
                    buckets[index].usage = found
                }
            }
            accounts.append(
                ObservedObjectAccount(
                    accountId: account.accountID, generation: account.generation, lastError: problem,
                    buckets: buckets, keys: keys, roles: roles, usage: usage?.account))
        }
        let known = Set(settings.accounts.values.flatMap { $0.buckets.values.map(\.bucketID) })
        realizedBuckets = realizedBuckets.filter { known.contains($0.key) }
        let knownKeys = Set(settings.accounts.values.flatMap { $0.keys.values.map(\.keyID) })
        realizedKeys = realizedKeys.filter { knownKeys.contains($0.key) }
        let knownRoles = Set(settings.accounts.values.flatMap { $0.roles.values.map(\.roleID) })
        realizedRoles = realizedRoles.filter { knownRoles.contains($0.key) }
        emptying = emptying.filter { known.contains($0.key) }
        let knownAccounts = Set(settings.accounts.values.map(\.accountID))
        measured = measured.filter { knownAccounts.contains($0.key) }
        return ObservedObjectStorage(
            gatewayId: settings.gatewayID, generation: settings.generation, release: release, clusterId: cluster,
            accounts: accounts)
    }

    /// What is in the account, as of the last time that it was asked. Nothing
    /// depends on it, so trouble with it is only logged.
    private func usage(
        of account: DesiredObjectAccount, _ client: ObjectGatewayClient
    ) async -> ObjectGatewayClient.Usage? {
        let last = measured[account.accountID]
        if let last, now() < last.at + Self.usageInterval { return last.usage }
        var usage = last?.usage
        do {
            usage = try await client.usage(of: account)
        } catch {
            logger.warning("The usage of object storage account \(account.accountID) is unknown: \(error)")
        }
        measured[account.accountID] = (usage, now())
        return usage
    }

    // MARK: Buckets

    /// One request to delete everything in a bucket.
    private struct Emptying {
        let number: Int64
        /// Nil when it is over.
        var progress: ObjectGatewayClient.EmptyingProgress? = .init()
        var problem: String?
    }

    /// The buckets, keys and roles of one account that this look got to. `account`
    /// is `wanted` without them.
    private func manage(
        _ wanted: DesiredObjectAccount, _ account: DesiredObjectAccount, _ settings: DesiredObjectStorage,
        _ client: ObjectGatewayClient, until deadline: ContinuousClock.Instant
    ) async -> ([ObservedObjectBucket], [ObservedObjectKey], [ObservedObjectRole]) {
        let keys = await manage(wanted.keys.values, in: account, settings, client)
        var roles: [ObservedObjectRole] = []
        // A role opens nothing without a bucket.
        var keysAreRight = keys.count == wanted.keys.values.count && !keys.contains(where: \.hasLastError)
        if !wanted.roles.values.isEmpty || !wanted.buckets.values.isEmpty {
            let outcome = await manage(wanted.roles.values, in: account, settings, client)
            roles = outcome.reports
            keysAreRight = keysAreRight && outcome.areRight
        }
        var reports: [ObservedObjectBucket] = []
        for wanted in wanted.buckets.values {
            guard isCurrent(settings) else { break }
            var bucket = wanted
            bucket.clearEmptying()
            var report = ObservedObjectBucket(bucketId: bucket.bucketID, generation: bucket.generation)
            do {
                let last = realizedBuckets[bucket.bucketID]
                if last?.bucket != bucket || last.map({ now() >= $0.at + Self.accountInterval }) ?? true {
                    realizedBuckets[bucket.bucketID] = nil
                    try await client.realize(
                        bucket, in: account, as: manager(of: account, client), mayCreate: keysAreRight)
                    if desired == settings { realizedBuckets[bucket.bucketID] = (bucket, now()) }
                }
                if wanted.hasEmptying, !wanted.isDeleted {
                    try await empty(wanted, client, as: manager(of: account, client), until: deadline)
                    if let done = emptying[bucket.bucketID], done.progress == nil {
                        report.emptied = done.number
                        report.optionalEmptyingError = done.problem
                    }
                }
            } catch ObjectGatewayError.superseded {
                break
            } catch ObjectGatewayError.holdsObjects {
                report.holdsObjects = true
            } catch {
                report.lastError = "\(error)"
            }
            reports.append(report)
        }
        return (reports, keys, roles)
    }

    /// The keys of one account that this look got to.
    private func manage(
        _ keys: [DesiredObjectKey], in account: DesiredObjectAccount, _ settings: DesiredObjectStorage,
        _ client: ObjectGatewayClient
    ) async -> [ObservedObjectKey] {
        var reports: [ObservedObjectKey] = []
        for wanted in keys {
            guard isCurrent(settings) else { break }
            // The control plane forgets the secret once the gateway has it.
            var key = wanted
            key.clearSecretKey()
            var report = ObservedObjectKey(keyId: key.keyID, generation: key.generation)
            let last = realizedKeys[key.keyID]
            if last?.key != key || last.map({ now() >= $0.at + Self.accountInterval }) ?? true {
                realizedKeys[key.keyID] = nil
                do {
                    if wanted.isDeleted {
                        try await client.revoke(wanted, in: account)
                    } else {
                        try await client.realize(wanted, in: account, as: manager(of: account, client))
                    }
                    if desired == settings { realizedKeys[key.keyID] = (key, now()) }
                } catch ObjectGatewayError.superseded {
                    break
                } catch {
                    report.lastError = "\(error)"
                }
            }
            reports.append(report)
        }
        return reports
    }

    /// The roles of one account that this look got to, and whether none of them can
    /// open a bucket that it shouldn't.
    private func manage(
        _ roles: [DesiredObjectRole], in account: DesiredObjectAccount, _ settings: DesiredObjectStorage,
        _ client: ObjectGatewayClient
    ) async -> (reports: [ObservedObjectRole], areRight: Bool) {
        let isOld = { (at: ContinuousClock.Instant) in self.now() >= at + Self.accountInterval }
        let issuer = settings.optionalIdentityIssuer
        let roleNames = roles.map(\.gatewayName).sorted()
        var issuers: Set<String> = []
        if let issuer,
            roles.contains(where: {
                $0.hasUsableIdentity(issuer: issuer) && (!$0.reads.values.isEmpty || !$0.writes.values.isEmpty)
            })
        {
            issuers.insert(issuer)
        }
        let last = tidiedRoles[account.accountID]
        var problem: (any Error)?
        if last?.roleNames != roleNames || last?.issuers != issuers || last.map({ isOld($0.at) }) ?? true {
            tidiedRoles[account.accountID] = nil
            do {
                let manager = try await manager(of: account, client)
                try await client.deleteRoles(except: roleNames, as: manager)
                try await client.ensureIssuers(issuers, in: account, as: manager)
                if desired == settings { tidiedRoles[account.accountID] = (roleNames, issuers, now()) }
            } catch {
                problem = error
            }
        }
        var areRight = problem == nil
        var reports: [ObservedObjectRole] = []
        for role in roles {
            guard isCurrent(settings) else { return (reports, false) }
            var report = ObservedObjectRole(roleId: role.roleID, generation: role.generation)
            do {
                // Never publish a replacement before retiring the previous role.
                if role.hasServiceAccountSubjects, let problem { throw problem }
                let last = realizedRoles[role.roleID]
                if last?.role != role || last.map({ isOld($0.at) }) ?? true {
                    realizedRoles[role.roleID] = nil
                    try await client.realize(role, in: account, issuer: issuer, as: manager(of: account, client))
                    if desired == settings { realizedRoles[role.roleID] = (role, now()) }
                }
                // Without these the role is right, but of no use.
                if !role.reads.values.isEmpty || !role.writes.values.isEmpty {
                    if let problem { throw problem }
                    guard let issuer else { throw ObjectGatewayError.noIssuer }
                    if role.hasServiceAccountSubjects, !role.hasUsableIdentity(issuer: issuer) {
                        throw ObjectGatewayError.noServiceIdentity
                    }
                    if temporaryCredentialsAt.map(isOld) ?? true {
                        temporaryCredentialsAt = nil
                        try await client.checkTemporaryCredentials(as: manager(of: account, client))
                        if desired == settings { temporaryCredentialsAt = now() }
                    }
                }
            } catch ObjectGatewayError.superseded {
                return (reports, false)
            } catch {
                if realizedRoles[role.roleID] == nil { areRight = false }
                report.lastError = "\(error)"
            }
            reports.append(report)
        }
        return (reports, areRight)
    }

    private func manager(of account: DesiredObjectAccount, _ client: ObjectGatewayClient) async throws -> S3Credentials
    {
        if let known = managers[account.accountID] { return known }
        let manager = try await client.manager(of: account)
        managers[account.accountID] = manager
        return manager
    }

    /// Goes on where the last look stopped. A request that is over isn't carried
    /// out again: by now there may be new objects.
    private func empty(
        _ bucket: DesiredObjectBucket, _ client: ObjectGatewayClient, as manager: S3Credentials,
        until deadline: ContinuousClock.Instant
    ) async throws {
        var state = emptying[bucket.bucketID] ?? Emptying(number: bucket.emptying)
        if state.number != bucket.emptying { state = Emptying(number: bucket.emptying) }
        defer { emptying[bucket.bucketID] = state }
        while let progress = state.progress {
            guard now() < deadline else {
                // The rest of it needn't wait for a minute.
                lastLook = nil
                return
            }
            do {
                state.progress = try await client.deletePage(of: bucket, from: progress, as: manager)
            } catch let error as ObjectGatewayError {
                guard case .lockedObjects = error else { throw error }
                state.progress = nil
                state.problem = error.description
            }
        }
    }
}
