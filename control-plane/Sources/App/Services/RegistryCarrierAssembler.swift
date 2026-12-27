import Fluent
import Foundation
import Metrics
import SQLKit
import StratoShared
import Vapor

extension DesiredStateAssembler {
    /// A stored pull secret, decrypted for registry calls.
    struct RegistryPullMaterial: Sendable {
        let basic: RegistryBasicCredential
        let cacheKey: RegistryCredentialCache.Key
    }

    /// Registry work for a host's sandboxes at sync assembly (issue #414): pins
    /// unpinned tags to their manifest digest and derives the short-lived pull
    /// credentials the sync carries. Best effort throughout: a registry that is
    /// down or slow must not hold up the sync, which also carries state changes
    /// for already-materialized workloads. So the calls run in
    /// `SandboxRegistryLookups`, all at once, and this waits for them only for a
    /// short total time (STR-388).
    ///
    /// Digest pinning happens at most once per sandbox: the resolved digest is
    /// persisted (a targeted column update, so concurrent observed-state
    /// writes on the row are untouched) and never re-resolved, which is what
    /// makes convergence immutable: a re-tagged image cannot change a sandbox
    /// out from under its generation. Deliberately no generation bump: the pin
    /// matters to agents that have not materialized the sandbox yet, and must
    /// not re-converge ones that have.
    ///
    /// Sets `imageDigest` on the given models and returns credentials by
    /// sandbox ID.
    func sandboxRegistryMaterial(
        _ sandboxes: [Sandbox],
        secretsByProject: [UUID: [RegistryPullSecret]]
    ) async -> [UUID: RegistryCredential] {
        var credentials: [UUID: RegistryCredential] = [:]
        var requests: [SandboxRegistryLookups.Key: SandboxRegistryLookups.Request] = [:]
        var knownPins: [String: Set<UUID>] = [:]
        var waiting: [(sandbox: Sandbox, id: UUID, key: SandboxRegistryLookups.Key)] = []

        for sandbox in sandboxes {
            // A sandbox on its way out pulls nothing: no digest pin, no
            // credential material toward the agent tearing it down.
            guard let sandboxID = sandbox.id, sandbox.desiredStatus != .absent else { continue }

            guard let ref = OCIImageReference.parse(sandbox.image) else {
                app.logger.warning(
                    "Sandbox image reference is unparseable; syncing without digest or credential",
                    metadata: [
                        "image": .string(sandbox.image),
                        "strato.sandbox.id": .string(sandboxID.uuidString),
                    ])
                continue
            }

            let secret = pullMaterial(
                for: ref, secrets: secretsByProject[sandbox.$project.id] ?? [])
            // A reference that names its digest needs no registry to pin it, nor
            // does a tag that was just looked up.
            if sandbox.imageDigest == nil {
                var known = ref.digest
                if known == nil {
                    known = await app.sandboxRegistryLookups.recentDigest(for: ref, secret: secret?.cacheKey)
                }
                if let known {
                    sandbox.imageDigest = known
                    knownPins[known, default: []].insert(sandboxID)
                }
            }
            // What the sync carries if the registry does not answer in time. The
            // same as when it cannot be reached: the agent resolves the tag
            // itself (accepting the mutability) and refuses, as this side does,
            // to present the stored secret to a plaintext token realm.
            if let secret { credentials[sandboxID] = Self.storedCredential(ref: ref, basic: secret.basic) }

            // Gated on the failure backoff: a pin that cannot succeed (registry
            // down, anonymous rate limit, a pull secret that no longer
            // authenticates) leaves `imageDigest` nil, so without the gate every
            // assembly would retry it. That would have the control plane
            // hammering the registry hardest for exactly the sandbox whose
            // registry is already unhealthy.
            var pinsDigest = false
            if sandbox.imageDigest == nil {
                pinsDigest = await app.registryOperationBackoff.shouldAttempt(Self.pinBackoffKey(ref))
            }
            var mintsToken = false
            if let secret {
                if let cached = await app.registryCredentialCache.credential(for: secret.cacheKey) {
                    credentials[sandboxID] = cached
                } else {
                    mintsToken = await app.registryOperationBackoff.shouldAttempt(Self.mintBackoffKey(ref))
                }
            }
            guard pinsDigest || mintsToken else { continue }

            let key = SandboxRegistryLookups.Key(
                registry: ref.registry, repository: ref.repository, tag: ref.tag,
                secret: secret?.cacheKey, pinsDigest: pinsDigest)
            waiting.append((sandbox, sandboxID, key))
            if requests[key] == nil {
                requests[key] = SandboxRegistryLookups.Request(
                    sandboxIDs: [sandboxID],
                    operation: registryLookup(ref: ref, secret: secret, pinsDigest: pinsDigest))
            } else {
                requests[key]?.sandboxIDs.insert(sandboxID)
            }
        }
        // One update per image, however many sandboxes a burst created from it.
        for (digest, sandboxIDs) in knownPins {
            await app.persistImageDigest(digest, for: sandboxIDs)
        }
        guard !requests.isEmpty else { return credentials }

        let material = await app.sandboxRegistryLookups.material(for: requests)
        for (sandbox, sandboxID, key) in waiting {
            guard let found = material[key] else { continue }
            if let digest = found.imageDigest { sandbox.imageDigest = digest }
            credentials[sandboxID] = found.credential
        }
        let unfinished = Set(requests.keys.filter { material[$0] == nil }.map(\.registry))
        if !unfinished.isEmpty {
            app.logger.notice(
                "Registry lookups are still in progress; syncing sandboxes without them",
                metadata: ["registries": .array(unfinished.sorted().map { .string($0) })])
        }
        return credentials
    }

    private func pullMaterial(
        for ref: OCIImageReference, secrets: [RegistryPullSecret]
    ) -> RegistryPullMaterial? {
        guard let row = secrets.first(where: { $0.registry == ref.registry }) else { return nil }
        do {
            return RegistryPullMaterial(
                basic: RegistryBasicCredential(
                    username: row.username,
                    password: try app.secretsEncryption.decrypt(row.secret)),
                cacheKey: RegistryCredentialCache.Key(
                    secretID: row.id,
                    registry: ref.registry,
                    repository: ref.repository,
                    username: row.username,
                    encryptedSecret: row.secret))
        } catch {
            app.logger.error(
                "Failed to decrypt registry pull secret; treating the image as public",
                metadata: [
                    "registry": .string(row.registry),
                    "error": .string(error.localizedDescription),
                ])
            return nil
        }
    }

    /// The registry calls for one image, as work that can outlive the assembly.
    /// Everything it uses is captured now, because it can still be running when
    /// shutdown clears the application's storage.
    private func registryLookup(
        ref: OCIImageReference, secret: RegistryPullMaterial?, pinsDigest: Bool
    ) -> @Sendable () async -> SandboxRegistryLookups.Material {
        let client = app.registryClient
        let backoff = app.registryOperationBackoff
        let cache = app.registryCredentialCache
        let logger = app.logger
        return {
            var material = SandboxRegistryLookups.Material()
            if pinsDigest {
                do {
                    material.imageDigest = try await client.resolveDigest(for: ref, credential: secret?.basic)
                    await backoff.recordSuccess(Self.pinBackoffKey(ref))
                } catch {
                    // A later sync retries the pin, after the cooldown and not
                    // on the very next assembly.
                    await backoff.recordFailure(Self.pinBackoffKey(ref))
                    logger.warning(
                        "Failed to resolve sandbox image tag to a digest; syncing unpinned",
                        metadata: [
                            "registry": .string(ref.registry),
                            "repository": .string(ref.repository),
                            "error": .string(error.localizedDescription),
                        ])
                }
            }
            if let secret {
                material.credential = await Self.registryCredential(
                    ref: ref, secret: secret, client: client, backoff: backoff, cache: cache, logger: logger)
            }
            return material
        }
    }

    /// The pull credential half of `registryLookup`.
    private static func registryCredential(
        ref: OCIImageReference,
        secret: RegistryPullMaterial,
        client: any RegistryClientProtocol,
        backoff: RegistryOperationBackoff,
        cache: RegistryCredentialCache,
        logger: Logger
    ) async -> RegistryCredential? {
        if let cached = await cache.credential(for: secret.cacheKey) {
            return cached
        }

        // Only *successful* mints are cached, so without a backoff a token
        // service that is down would be re-dialed on every assembly, the same
        // hammering the digest pin avoids, and on the same trigger.
        let backoffKey = mintBackoffKey(ref)
        guard await backoff.shouldAttempt(backoffKey) else {
            return storedCredential(ref: ref, basic: secret.basic)
        }

        do {
            if let token = try await client.mintPullToken(for: ref, credential: secret.basic) {
                let credential = RegistryCredential(
                    registry: ref.registry,
                    username: secret.basic.username,
                    password: token.token,
                    expiresAt: token.expiresAt,
                    bearer: true)
                await cache.store(credential, for: secret.cacheKey)
                await backoff.recordSuccess(backoffKey)
                return credential
            }
            // A registry with no token service is a permanent property of the
            // registry, not a failure — recording success keeps it off the
            // backoff so the (cheap) probe stays on its normal path.
            await backoff.recordSuccess(backoffKey)
        } catch let error as RegistryClientError {
            // Policy refusal (e.g. plaintext token realm), not transience:
            // a Basic fallback would hand the agent the stored secret to
            // present to the very endpoint the client just refused. Send
            // nothing; the pull fails loudly agent-side instead.
            logger.warning(
                "Refusing to send registry credential for sandbox image",
                metadata: [
                    "registry": .string(ref.registry),
                    "error": .string(error.localizedDescription),
                ])
            return nil
        } catch {
            await backoff.recordFailure(backoffKey)
            logger.warning(
                "Failed to mint a registry pull token; falling back to the stored credential",
                metadata: [
                    "registry": .string(ref.registry),
                    "error": .string(error.localizedDescription),
                ])
        }

        return storedCredential(ref: ref, basic: secret.basic)
    }

    private static func pinBackoffKey(_ ref: OCIImageReference) -> RegistryOperationBackoff.Key {
        RegistryOperationBackoff.Key(
            operation: .resolveDigest, registry: ref.registry, repository: ref.repository)
    }

    private static func mintBackoffKey(_ ref: OCIImageReference) -> RegistryOperationBackoff.Key {
        RegistryOperationBackoff.Key(
            operation: .mintPullToken, registry: ref.registry, repository: ref.repository)
    }

    /// Basic-only registry, or its token service is unreachable from the
    /// control plane: the stored credential is the only material that can
    /// authorize the pull. Agents hold it in memory only (wire contract).
    private static func storedCredential(
        ref: OCIImageReference, basic: RegistryBasicCredential
    ) -> RegistryCredential {
        RegistryCredential(
            registry: ref.registry,
            username: basic.username,
            password: basic.password,
            expiresAt: nil,
            bearer: false)
    }
}
