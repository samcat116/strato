import Fluent
import Foundation
import Synchronization
import Testing
import Vapor
import VaporTesting

import AppTestSupport
@testable import App

/// IAM phase 3 (issue #480): the per-replica compiled policy set and its
/// invalidation through the policy-set version watch (#479).
@Suite("Cedar Policy Set Cache Tests", .serialized, .postgresFixture)
final class CedarPolicySetCacheTests {

    private func withApp(_ test: (Application) async throws -> Void) async throws {
        let app = try await Application.makeForTesting()
        do {
            try await configure(app)
            try await test(app)
        } catch {
            try await app.shutdownForTesting()
            throw error
        }
        try await app.shutdownForTesting()
    }

    @Test("A fresh database builds the static set at the current version")
    func freshBuild() async throws {
        try await withApp { app in
            let cache = CedarPolicySetCache(logger: app.logger)
            let expectedVersion = try await PolicySetVersionService.current(on: app.db)
            await cache.reconcile(version: expectedVersion, on: app.db)

            let built = await cache.current
            #expect(built != nil)
            #expect(built?.version == expectedVersion)
            #expect(built?.conditionalPolicies.isEmpty == true)
            #expect(built?.policyText.contains("@id(\"platform-system-admin\")") == true)
            #expect(built?.schemaText.contains("entity Folder") == true)
            // The default engine is the real one: the artifact holds parsed,
            // schema-validated policies (issue #481).
            #expect(built?.artifact is SwiftCedarEngine.Compiled)

            // Idempotent: reconciling at the same version keeps the build
            // rather than redoing it — this runs on every periodic tick.
            await cache.reconcile(version: expectedVersion, on: app.db)
            let after = await cache.current
            #expect(after?.builtAt == built?.builtAt)
        }
    }

    @Test("Only a policy with a condition is compiled, and one that doesn't compile is left out alone")
    func conditionsCompile() async throws {
        try await withApp { app in
            let org = try await TestDataBuilder(db: app.db).createOrganization(name: "Cache Org")
            let node = IAMNode(type: .organization, id: org.id!)
            let plain = try await saveBlock(["volume:*"], at: node, on: app.db)
            let conditional = try await saveBlock(
                ["vm:*"], at: node, when: "context has mfa && context.mfa", on: app.db)
            // What an upgrade that drops an action leaves behind.
            let broken = try await saveBlock(
                ["vm:*"], at: node, when: #"action == Action::"no:such-action""#, on: app.db)

            let cache = CedarPolicySetCache(logger: app.logger)
            await cache.rebuild(version: 1, on: app.db)

            let built = try #require(await cache.current)
            #expect(built.version == 1)
            #expect(Set(built.conditionalPolicies.keys) == [conditional.id!])
            #expect(built.policyText.contains(AccessPolicy.decisionID(conditional.id!)))
            for left in [plain, broken] {
                #expect(!built.policyText.contains(AccessPolicy.decisionID(left.id!)))
            }
        }
    }

    @Test("A version change observed by the watch rebuilds the compiled set")
    func versionChangeRebuilds() async throws {
        try await withApp { app in
            // Wire the cache to the version watch the way boot does (the
            // .testing environment skips the auto-start on purpose). The
            // watch's initial refresh is what performs the boot-time build.
            await app.startCedarPolicySetCache()
            await app.policySetVersion.refresh(on: app.db)
            let initialVersion = try await PolicySetVersionService.current(on: app.db)
            let before = await app.cedarPolicySet.current
            #expect(before?.version == initialVersion)
            #expect(before?.conditionalPolicies.isEmpty == true)

            let builder = TestDataBuilder(db: app.db)
            let org = try await builder.createOrganization(name: "Watch Org")
            let node = IAMNode(type: .organization, id: org.id!)
            let policy = try await PolicySetVersionService.withPolicySetChange(on: app.db) { transaction in
                try await saveBlock(["sandbox:*"], at: node, when: "context has mfa", on: transaction)
            }

            // The refresh is what the Valkey nudge and the periodic re-read
            // both funnel into.
            await app.policySetVersion.refresh(on: app.db)

            let after = await app.cedarPolicySet.current
            #expect(after?.version == initialVersion + 1)
            #expect(after?.conditionalPolicies.keys.contains(policy.id!) == true)
        }
    }

    @Test("A failed rebuild keeps the previous set — stale beats broken")
    func failedRebuildKeepsPrevious() async throws {
        try await withApp { app in
            final class ToggleEngine: CedarEngine, Sendable {
                struct Failure: Error {}
                struct Artifact: CedarCompiledPolicySet {
                    func authorize(
                        principal: CedarEntityUID, action: String, resource: CedarEntityUID,
                        context: CedarValue, entitiesJSON: String
                    ) throws -> CedarCheckDecision {
                        CedarCheckDecision(allowed: false, determiningPolicyIDs: [], evaluationErrors: [])
                    }
                }
                private let failureState = Mutex(false)
                var failing: Bool {
                    get { failureState.withLock { $0 } }
                    set { failureState.withLock { $0 = newValue } }
                }
                func compile(schemaText: String, policies: [CedarPolicySource]) throws -> any CedarCompiledPolicySet {
                    if failing { throw Failure() }
                    return Artifact()
                }
            }

            let engine = ToggleEngine()
            let cache = CedarPolicySetCache(engine: engine, logger: app.logger)
            await cache.rebuild(version: 1, on: app.db)
            let first = await cache.current
            #expect(first?.version == 1)

            engine.failing = true
            await cache.rebuild(version: 2, on: app.db)
            let second = await cache.current
            // An empty set would deny everything (or drop the ceilings); the
            // stale one converges on the next nudge or periodic re-read.
            #expect(second?.version == 1)
            #expect(second?.builtAt == first?.builtAt)

            // The periodic reconcile is the retry path: the version cache
            // already advanced, so no further change event is coming — the
            // level-triggered tick has to keep re-driving the rebuild until
            // it lands.
            engine.failing = false
            await cache.reconcile(version: 2, on: app.db)
            let third = await cache.current
            #expect(third?.version == 2)
        }
    }
}
