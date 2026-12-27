import Fluent
import Foundation
import StratoShared
import Vapor

/// Runs the registry calls sandbox images need outside the desired-state
/// assembly that asked for them (STR-388).
///
/// Assembly happens while an agent's poll waits, and the message it builds
/// carries everything else on that host. So a lookup belongs to this replica
/// rather than to the poll: an assembly waits for a short, shared budget and
/// then syncs with whatever is known, while the lookup keeps going and leaves
/// its result where the next assembly finds it (the sandbox row for a digest,
/// `RegistryCredentialCache` for a token).
///
/// Assemblies asking for the same image with the same credential share one
/// lookup, and one that comes within `tagLifetime` reuses its digest. Replica-local
/// and lossy by design: a restart simply looks up again.
actor SandboxRegistryLookups {
    struct Key: Hashable, Sendable {
        let registry: String
        let repository: String
        let tag: String
        let secret: RegistryCredentialCache.Key?
        let pinsDigest: Bool
    }

    struct Material: Sendable {
        var imageDigest: String?
        var credential: RegistryCredential?
    }

    struct Request: Sendable {
        var sandboxIDs: Set<UUID>
        let operation: @Sendable () async -> Material
    }

    /// Lookups in progress against one registry at a time. Assemblies used to
    /// be serial, so without a cap a burst of distinct images would now reach
    /// the registry all at once.
    static let maxConcurrentPerRegistry = 4

    /// How long a registry that used up a wait budget is not waited for again.
    /// Its lookups still run. Without this, every assembly in a slow stretch
    /// would pay the budget.
    static let slowRegistryCooldown: Duration = .seconds(60)

    /// How long a tag is taken to still name the digest it last resolved to.
    /// The registry call is a large part of a sandbox's startup time, and a
    /// burst of creates usually names one image. The price is that a tag that
    /// moves can be picked up this much later.
    private let tagLifetime: Duration

    private struct Lookup {
        var request: Request
        var batchIDs: Set<UUID> = []
        let requestedAt = ContinuousClock.now
    }

    /// One assembly waiting on its lookups.
    private struct Batch {
        var pending: Set<Key>
        var results: [Key: Material] = [:]
        var continuation: CheckedContinuation<Void, Never>?
    }

    private let backgroundTasks: BackgroundTaskRegistry
    private let budget: Duration
    private let persistDigest: @Sendable (String, Set<UUID>) async -> Void

    private var lookups: [Key: Lookup] = [:]
    private var queued: [String: [Key]] = [:]
    private var runningCount: [String: Int] = [:]
    private var slowUntil: [String: ContinuousClock.Instant] = [:]
    private var batches: [UUID: Batch] = [:]
    private var recentDigests: [Key: (digest: String, expires: ContinuousClock.Instant)] = [:]

    init(
        backgroundTasks: BackgroundTaskRegistry, budget: Duration, tagLifetime: Duration = .seconds(60),
        persistDigest: @escaping @Sendable (String, Set<UUID>) async -> Void
    ) {
        self.backgroundTasks = backgroundTasks
        self.budget = budget
        self.tagLifetime = tagLifetime
        self.persistDigest = persistDigest
    }

    /// The digest this image's tag resolved to within `tagLifetime`. Keyed on the
    /// credential too, so a project never learns a digest it could not look up.
    func recentDigest(for ref: OCIImageReference, secret: RegistryCredentialCache.Key?) -> String? {
        let key = Key(
            registry: ref.registry, repository: ref.repository, tag: ref.tag, secret: secret, pinsDigest: true)
        guard let recent = recentDigests[key], ContinuousClock.now < recent.expires else { return nil }
        return recent.digest
    }

    /// Start or join every lookup in `requests` and return the ones that finish
    /// within the budget. A key missing from the result is still in progress.
    func material(for requests: [Key: Request]) async -> [Key: Material] {
        let batchID = UUID()
        let now = ContinuousClock.now
        let waited = Set(requests.keys.filter { slowUntil[$0.registry].map { now >= $0 } ?? true })
        batches[batchID] = Batch(pending: waited)
        for (key, request) in requests {
            if lookups[key] == nil {
                lookups[key] = Lookup(request: request)
                queued[key.registry, default: []].append(key)
            } else {
                lookups[key]?.request.sandboxIDs.formUnion(request.sandboxIDs)
            }
            if waited.contains(key) { lookups[key]?.batchIDs.insert(batchID) }
            startQueued(for: key.registry)
        }

        let timer = Task {
            try? await Task.sleep(for: budget, clock: .continuous)
            if !Task.isCancelled { self.expire(batchID) }
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                // The batch may already be settled, and `onCancel` may already
                // have fired: both run on this actor, so checking here leaves
                // no window in which neither side resumes the continuation.
                guard !Task.isCancelled, batches[batchID]?.pending.isEmpty == false else {
                    continuation.resume()
                    return
                }
                batches[batchID]?.continuation = continuation
            }
        } onCancel: {
            Task { await self.release(batchID) }
        }
        timer.cancel()
        return batches.removeValue(forKey: batchID)?.results ?? [:]
    }

    private func startQueued(for registry: String) {
        while runningCount[registry, default: 0] < Self.maxConcurrentPerRegistry,
            let key = queued[registry]?.first
        {
            queued[registry]?.removeFirst()
            if queued[registry]?.isEmpty == true { queued[registry] = nil }
            guard let operation = lookups[key]?.request.operation else { continue }
            runningCount[registry, default: 0] += 1
            backgroundTasks.spawn { await self.run(key, operation: operation) }
        }
    }

    private func run(_ key: Key, operation: @Sendable () async -> Material) async {
        // Counted from before the registry answers, when the tag surely still
        // named this digest.
        let expires = ContinuousClock.now + tagLifetime
        let material = await operation()
        if let digest = material.imageDigest {
            let now = ContinuousClock.now
            recentDigests = recentDigests.filter { $0.value.expires > now }
            recentDigests[key] = (digest, expires)
        }
        // Taken before persisting, so a sandbox that arrives meanwhile starts a
        // lookup of its own instead of joining one that would miss its row.
        let lookup = lookups.removeValue(forKey: key)
        runningCount[key.registry, default: 1] -= 1
        if runningCount[key.registry] == 0 { runningCount[key.registry] = nil }
        // Cancelled means shutdown is draining: start nothing new.
        if !Task.isCancelled { startQueued(for: key.registry) }
        guard let lookup else { return }

        if ContinuousClock.now - lookup.requestedAt < budget { slowUntil[key.registry] = nil }
        if let digest = material.imageDigest {
            await persistDigest(digest, lookup.request.sandboxIDs)
        }
        for batchID in lookup.batchIDs {
            guard batches[batchID]?.pending.remove(key) != nil else { continue }
            batches[batchID]?.results[key] = material
            if batches[batchID]?.pending.isEmpty == true { release(batchID) }
        }
    }

    private func expire(_ batchID: UUID) {
        guard let batch = batches[batchID] else { return }
        let now = ContinuousClock.now
        slowUntil = slowUntil.filter { $0.value > now }
        for key in batch.pending {
            slowUntil[key.registry] = now + Self.slowRegistryCooldown
        }
        release(batchID)
    }

    /// Ends a batch's wait, whether or not it has started waiting yet.
    private func release(_ batchID: UUID) {
        batches[batchID]?.pending = []
        batches[batchID]?.continuation?.resume()
        batches[batchID]?.continuation = nil
    }
}

extension Application {
    private struct SandboxRegistryLookupsKey: StorageKey, LockKey {
        typealias Value = SandboxRegistryLookups
    }

    private struct SandboxRegistryWaitBudgetKey: StorageKey {
        typealias Value = Duration
    }

    /// The longest one desired-state assembly waits for registries. A healthy
    /// registry answers the whole challenge, token, and manifest exchange well
    /// inside it. Settable, before the first assembly, so tests need not wait.
    var sandboxRegistryWaitBudget: Duration {
        get { storage[SandboxRegistryWaitBudgetKey.self] ?? .seconds(5) }
        set { setStorageValue(SandboxRegistryWaitBudgetKey.self, to: newValue) }
    }

    /// Registry lookups in progress on this replica, shared by all assemblies.
    var sandboxRegistryLookups: SandboxRegistryLookups {
        lazyService(SandboxRegistryLookupsKey.self) {
            SandboxRegistryLookups(
                backgroundTasks: backgroundTasks, budget: sandboxRegistryWaitBudget
            ) { [self] digest, sandboxIDs in
                await persistImageDigest(digest, for: sandboxIDs)
            }
        }
    }

    /// Pin sandboxes to a resolved digest. Only the first pin counts: a second
    /// lookup of a tag that moved in between must not change a sandbox out from
    /// under its generation.
    func persistImageDigest(_ digest: String, for sandboxIDs: Set<UUID>) async {
        guard let db = liveDB else { return }
        do {
            try await Sandbox.query(on: db)
                .filter(\.$id ~~ sandboxIDs)
                .filter(\.$imageDigest == nil)
                .set(\.$imageDigest, to: digest)
                .update()
            logger.info(
                "Pinned sandbox image tag to digest",
                metadata: [
                    "strato.sandbox.ids": .array(sandboxIDs.map { .string($0.uuidString) }),
                    "digest": .string(digest),
                ])
        } catch {
            logger.warning(
                "Failed to save a resolved sandbox image digest; a later sync resolves it again",
                metadata: ["digest": .string(digest), "error": .string("\(error)")])
        }
    }
}
