import Foundation
import Logging
import StratoShared
import Synchronization
import Testing

@testable import StratoAgentCore

/// The resolver's lifecycle state machine (STR-40).
///
/// Everything here was unassertable while the supervisor forked processes and
/// wrote files directly — which is how the failure-counter bug below survived
/// review the first time. `ResolverHosting` is injected for
/// `MetadataServerSpawning`'s reason, and these are the questions it buys: does
/// the backoff ever escalate, does adoption avoid a second child, and does a
/// stop that races a reconcile reap the wrong one.
@Suite("Resolver Supervisor")
struct ResolverSupervisorTests {

    private let a = UUID(uuidString: "AAAAAAAA-0000-0000-0000-000000000001")!
    private let b = UUID(uuidString: "BBBBBBBB-0000-0000-0000-000000000002")!

    private func request(
        _ networkIds: [UUID] = [], upstreams: [String] = ["1.1.1.1"]
    ) -> ResolverRenderRequest {
        ResolverRenderRequest(
            networks: networkIds.enumerated().map { index, id in
                CoreDNSZoneRenderer.Network(
                    networkId: id, bindAddresses: ["169.254.1.\(index)"], zones: [],
                    upstreams: upstreams, searchDomain: nil)
            })
    }

    /// A one-network request carrying `zone`.
    private func zoned(_ zone: DesiredDNSZone) -> ResolverRenderRequest {
        ResolverRenderRequest(networks: [
            CoreDNSZoneRenderer.Network(
                networkId: a, bindAddresses: ["169.254.1.0"], zones: [zone],
                upstreams: ["1.1.1.1"], searchDomain: nil)
        ])
    }

    private func supervisor(
        host: FakeResolverHost, clock: TestClock = TestClock()
    ) -> ResolverSupervisor {
        host.setClock(clock)
        return ResolverSupervisor(
            root: "/tmp/resolver-tests", host: host, now: { clock.now },
            restartScheduler: clock.restartScheduler,
            logger: Logger(label: "test"))
    }

    // MARK: - Start and stop

    @Test("A wanted network is written and started")
    func startsFromNothing() async {
        let host = FakeResolverHost()
        let supervisor = supervisor(host: host)
        await supervisor.reconcile(request([a]))

        #expect(await host.written() == 1)
        #expect(await host.spawned() == 1)
        #expect(await supervisor.isServing())
    }

    @Test("A configuration that can't be written is reported until it is written or not needed")
    func reportsConfigurationFailure() async {
        let host = FakeResolverHost()
        let supervisor = supervisor(host: host)
        func isUnconfigured() async -> Bool {
            if case .unconfigured = await supervisor.dependencyStatus() { true } else { false }
        }
        #expect(await supervisor.dependencyStatus() == .idle)
        host.failWrites(true)
        await supervisor.reconcile(request([a]))
        #expect(await isUnconfigured())

        await supervisor.reconcile(request([]))
        #expect(await supervisor.dependencyStatus() == .idle)

        await supervisor.reconcile(request([a]))
        host.failWrites(false)
        await supervisor.reconcile(request([a]))
        #expect(await supervisor.dependencyStatus() == .serving)

        host.failWrites(true)
        await supervisor.reconcile(request([a, b]))
        #expect(await isUnconfigured(), "it still serves the old names")
    }

    @Test("A crash is reported only while a network needs the resolver")
    func reportsCrashWhileNeeded() async {
        let host = FakeResolverHost()
        let supervisor = supervisor(host: host)
        await supervisor.reconcile(request([a]))
        await host.kill()
        #expect(await supervisor.dependencyStatus() == .failing(count: 1))

        await supervisor.reconcile(request([]))
        #expect(await supervisor.dependencyStatus() == .idle)
    }

    @Test("A converged network is left alone on the next sync")
    func convergedIsIdempotent() async {
        let host = FakeResolverHost()
        let supervisor = supervisor(host: host)
        await supervisor.reconcile(request([a]))
        await supervisor.reconcile(request([a]))

        #expect(await host.spawned() == 1, "a running resolver must not be restarted")
        #expect(await host.written() == 1, "unchanged configuration must not be rewritten")
    }

    @Test("A network no longer wanted is stopped and its directory removed")
    func unwantedIsStopped() async {
        let host = FakeResolverHost()
        let supervisor = supervisor(host: host)
        await supervisor.reconcile(request([a]))
        await supervisor.reconcile(request([]))

        #expect(await host.terminatedHandles() == 1)
        #expect(await host.removed() == 1)
        #expect(await !supervisor.isServing())
        #expect(await supervisor.failures() == 0, "an intentional stop is not a resolver failure")
    }

    @Test("A nil request list stops nothing")
    func nilStopsNothing() async {
        // The contract that matters most here: a control plane that cannot
        // describe this host must not take DNS away from every network on it.
        let host = FakeResolverHost()
        let supervisor = supervisor(host: host)
        await supervisor.reconcile(request([a]))
        await supervisor.reconcile(nil)

        #expect(await host.terminatedHandles() == 0)
        #expect(await supervisor.isServing())
    }

    @Test("A failed write blocks the start rather than running against a half-written Corefile")
    func failedWriteBlocksStart() async {
        let host = FakeResolverHost()
        await host.failWrites(true)
        let supervisor = supervisor(host: host)
        await supervisor.reconcile(request([a]))

        #expect(await host.spawned() == 0)
        // And it retries: the digest was left unset, so the next pass rewrites.
        await host.failWrites(false)
        await supervisor.reconcile(request([a]))
        #expect(await host.spawned() == 1)
    }

    @Test("A scheduled restart retries a pending configuration write")
    func scheduledRestartRetriesPendingWrite() async {
        let host = FakeResolverHost()
        let clock = TestClock()
        let supervisor = supervisor(host: host, clock: clock)

        await supervisor.reconcile(request([a]))
        host.failWrites(true)
        await supervisor.reconcile(request([a], upstreams: ["9.9.9.9"]))
        #expect(host.written() == 1, "the changed configuration write should fail")

        await host.kill()
        let delay = ResolverSupervisionPolicy.restartDelay(consecutiveFailures: 1)
        await clock.advance(by: TimeInterval(delay.components.seconds))

        #expect(host.spawned() == 1, "a failed write must still block the restart")
        #expect(clock.scheduledCount() == 1, "the failed deadline write must retain a retry")

        // No desired-state reconciliation after the exit: the next supervisor
        // deadline must write the pending configuration and start CoreDNS.
        host.failWrites(false)
        await clock.advance(by: TimeInterval(delay.components.seconds) - 0.5)
        #expect(host.spawned() == 1, "the write retry must retain the bounded delay")
        await clock.advance(by: 0.5)
        #expect(host.written() == 2)
        #expect(host.spawned() == 2)
        #expect(clock.scheduledCount() == 0)
        #expect(host.overlappingSpawns() == 0)
    }

    // MARK: - The failure counter

    @Test("A child that dies immediately escalates the backoff and reports a crash loop")
    func immediateDeathEscalates() async {
        // The bug this suite exists for. Every failure the backoff protects
        // against — an unparseable Corefile, `:53` already held — spawns
        // cleanly and exits a moment later. Resetting the counter on a
        // successful *spawn* pinned the delay at its first step forever, so
        // `crashLoopThreshold` was unreachable and most of the policy was dead
        // code as wired.
        let host = FakeResolverHost()
        let clock = TestClock()
        let supervisor = supervisor(host: host, clock: clock)

        await supervisor.reconcile(request([a]))
        // Each child reports its own instant exit and installs one wakeup.
        // After the first clock advance every child here was timer-started, so
        // reaching failure eight without any further reconciliation proves the
        // exit observer keeps the autonomous crash-loop backoff alive.
        for failure in 1...8 {
            await host.kill()
            #expect(await supervisor.failures() == failure)
            #expect(clock.scheduledCount() == 1)
            let delay = ResolverSupervisionPolicy.restartDelay(consecutiveFailures: failure)
            await clock.advance(by: TimeInterval(delay.components.seconds))
            #expect(await host.spawned() == failure + 1)
        }

        let failures = await supervisor.failures()
        #expect(
            failures >= ResolverSupervisionPolicy.crashLoopThreshold,
            "the backoff must escalate on repeated instant deaths; got \(failures)")
        #expect(await host.overlappingSpawns() == 0)
    }

    @Test("A child that ran a healthy stretch clears the counter when it exits")
    func healthyRunClearsTheCounter() async {
        // The other half: a resolver restarted by a config change days later
        // must not inherit a stale count and start at the backoff cap.
        let host = FakeResolverHost()
        let clock = TestClock()
        let supervisor = supervisor(host: host, clock: clock)

        // One instant death: the counter goes to 1.
        await supervisor.reconcile(request([a]))
        await host.kill()
        #expect(await supervisor.failures() == 1)

        // Then a replacement that runs a healthy stretch before exiting.
        let delay = ResolverSupervisionPolicy.restartDelay(consecutiveFailures: 1)
        await clock.advance(by: TimeInterval(delay.components.seconds))
        await clock.advance(by: ResolverSupervisionPolicy.healthyRuntimeSeconds + 1)
        await host.kill()
        // Cleared by the healthy run, then incremented by this exit: 1, not 2.
        #expect(await supervisor.failures() == 1)
        await supervisor.handOver()
    }

    @Test("Backoff suppresses a restart until its window passes")
    func backoffSuppressesRestart() async {
        let host = FakeResolverHost()
        let clock = TestClock()
        let supervisor = supervisor(host: host, clock: clock)

        await supervisor.reconcile(request([a]))
        await host.kill()
        // The exit callback imposes the window, so it must not restart in the
        // same turn.
        #expect(await host.spawned() == 1, "restart must wait for the backoff window")

        // Repeated syncs inside the window must reuse the same wakeup rather
        // than create a fleet of tasks that all try to spawn at its boundary.
        await supervisor.reconcile(request([a]))
        await supervisor.reconcile(request([a]))
        #expect(clock.scheduledCount() == 1)

        let delay = ResolverSupervisionPolicy.restartDelay(consecutiveFailures: 1)
        await clock.advance(by: TimeInterval(delay.components.seconds) - 0.5)
        #expect(await host.spawned() == 1, "restart must not run before the deadline")

        // No control-plane or DNS mutation after the exit: crossing the
        // supervisor's own deadline is sufficient to start the replacement.
        await clock.advance(by: 0.5)
        #expect(await host.spawned() == 2)
        #expect(clock.scheduledCount() == 0)
        #expect(await host.overlappingSpawns() == 0)
    }

    @Test("An address that appears ends the wait, but the failures still count until a run lasts")
    func newAddressEndsBackoff() async {
        // After a host restart CoreDNS exited six times for want of its address,
        // and then sat out another 26 seconds although it was there (STR-581).
        let host = FakeResolverHost()
        let clock = TestClock()
        let supervisor = supervisor(host: host, clock: clock)
        await supervisor.reconcile(request([a]))
        await host.kill()
        for failures in 1..<6 {
            let delay = ResolverSupervisionPolicy.restartDelay(consecutiveFailures: failures)
            await clock.advance(by: TimeInterval(delay.components.seconds))
            await host.kill()
        }
        #expect(host.spawned() == 6)
        #expect(await supervisor.failures() == 6)

        await supervisor.reconcile(request([a]))
        #expect(host.spawned() == 6, "a sync that changed nothing leaves the delay alone")

        await supervisor.reconcile(request([a]), addressesAppeared: true)
        #expect(host.spawned() == 7)
        #expect(await supervisor.isServing())
        #expect(clock.scheduledCount() == 0, "the old wakeup must not start a second one")
        #expect(await supervisor.failures() == 6)

        await host.kill()
        #expect(await supervisor.failures() == 7)
        #expect(host.spawned() == 7)
        #expect(host.overlappingSpawns() == 0)
    }

    @Test("An address that appears doesn't restart a running resolver")
    func newAddressLeavesRunningResolver() async {
        let host = FakeResolverHost()
        let supervisor = supervisor(host: host)
        await supervisor.reconcile(request([a]))
        await supervisor.reconcile(request([a, b]), addressesAppeared: true)
        #expect(host.spawned() == 1)
        #expect(host.terminatedHandles() == 0)
    }

    @Test("A resolver disabled during backoff is not restarted")
    func disablingCancelsRestart() async {
        let host = FakeResolverHost()
        let clock = TestClock()
        let supervisor = supervisor(host: host, clock: clock)

        await supervisor.reconcile(request([a]))
        await host.kill()
        #expect(clock.scheduledCount() == 1)

        await supervisor.reconcile(request([]))
        #expect(clock.scheduledCount() == 0)

        await clock.advance(by: 300)
        #expect(host.spawned() == 1)
    }

    // MARK: - Handover

    @Test("An agent that stops leaves DNS running for the next one, and late work changes nothing")
    func handsOverRunningResolver() async {
        let host = FakeResolverHost()
        let original = supervisor(host: host)
        await original.reconcile(request([a]))
        await original.handOver()
        #expect(host.handedOver() == [1001])
        #expect(host.terminatedHandles() == 0)
        #expect(host.removed() == 0)
        await original.reconcile(request([b]))
        await original.reconcile(request([]))
        await original.claim()
        await original.handOver()
        #expect(host.spawned() == 1)
        #expect(host.written() == 1)
        #expect(host.claims() == 1)
        #expect(host.handedOver() == [1001])
        #expect(await original.isServing())
    }

    @Test("DNS is stopped when nothing would stop it later")
    func stopsWithoutAHandover() async {
        let host = FakeResolverHost()
        host.refuseHandovers()
        let original = supervisor(host: host)
        await original.reconcile(request([a]))
        await original.handOver()
        #expect(host.terminatedHandles() == 1)
        #expect(host.removed() == 1)
        #expect(await !original.isServing())
    }

    @Test("A stop fences a scheduled restart even when a failed child is already gone")
    func handoverFencesLateRestart() async {
        let host = FakeResolverHost()
        let clock = TestClock()
        let original = supervisor(host: host, clock: clock)
        await original.reconcile(request([a]))
        await host.kill()
        #expect(clock.scheduledCount() == 1)
        await original.handOver()
        #expect(clock.scheduledCount() == 0)
        await clock.advance(by: 300)
        await original.reconcile(request([b]))
        #expect(host.spawned() == 1)
        #expect(host.handedOver().isEmpty)
        #expect(await !original.isServing())
    }

    @Test("An agent stopped before its first sync hands on the resolver it found")
    func handsOnBeforeFirstSync() async {
        let host = FakeResolverHost()
        host.setAdoptable(AdoptableResolver(pid: 4242, isOutdated: true))
        let successor = supervisor(host: host)
        await successor.handOver()
        #expect(host.handedOver() == [4242])
        #expect(host.terminatedPIDs().isEmpty)
    }

    @Test("A host that was emptied has no resolver to hand over")
    func nothingToHandOverAfterDrain() async {
        let host = FakeResolverHost()
        let original = supervisor(host: host)
        await original.reconcile(request([a]))
        await original.reconcile(request([]))
        await original.handOver()
        #expect(host.terminatedHandles() == 1)
        #expect(host.removed() == 1)
        #expect(host.spawned() == 1)
        #expect(host.handedOver().isEmpty)
    }

    @Test("An agent that is up without a sync takes over once")
    func claimsOnce() async {
        let host = FakeResolverHost()
        let successor = supervisor(host: host)
        await successor.claim()
        await successor.claim()
        #expect(host.claims() == 1)
        #expect(host.written() == 0)
    }

    @Test("An agent takes over before it looks for the resolver that it adopts")
    func claimsBeforeAdopting() async {
        let host = FakeResolverHost()
        host.setAdoptable(AdoptableResolver(pid: 4242))
        host.stopAdoptableOnClaim()
        let successor = supervisor(host: host)
        await successor.reconcile(request([a]))
        #expect(host.spawned() == 1)
    }

    @Test(
        "Only an agent that is rejected before its first sync gives back the time it found",
        arguments: [(true, false, 700.0), (false, false, nil), (true, true, nil)])
    func deadlineAfterRejection(rejected: Bool, synced: Bool, latest: TimeInterval?) async {
        let host = FakeResolverHost()
        host.setAdoptable(AdoptableResolver(pid: 4242))
        host.setDeadline(700)
        let successor = supervisor(host: host)
        await successor.claim()
        if synced { await successor.reconcile(request([a])) }
        await successor.handOver(afterRejection: rejected)
        #expect(host.handedOver() == [4242])
        #expect(host.latestDeadline() == latest)
    }

    // MARK: - Adoption

    @Test("A resolver a previous agent left running is adopted, not duplicated")
    func adoptionAvoidsASecondChild() async {
        // Starting a second CoreDNS into the same namespace would fail to bind
        // :53 and crash-loop beside a perfectly healthy one.
        let host = FakeResolverHost()
        await host.setAdoptable(AdoptableResolver(pid: 4242))
        let supervisor = supervisor(host: host)

        await supervisor.reconcile(request([a]))
        #expect(await host.spawned() == 0, "an adopted resolver must not be respawned")
        // Its configuration is rewritten, because what the previous agent wrote
        // is not known to match current desired state.
        #expect(await host.written() == 1)
    }

    @Test("A resolver that runs a replaced program is started again from the new one")
    func replacesOutdatedResolver() async {
        let host = FakeResolverHost()
        host.setAdoptable(AdoptableResolver(pid: 4242, isOutdated: true))
        let supervisor = supervisor(host: host)

        await supervisor.reconcile(nil)
        #expect(host.terminatedPIDs().isEmpty, "a sync with no opinion stops nothing")
        await supervisor.reconcile(request([a]))
        await supervisor.reconcile(request([a]))
        #expect(host.terminatedPIDs() == [4242])
        #expect(host.spawned() == 1)
        #expect(await supervisor.failures() == 0)
        #expect(await supervisor.isServing())
    }

    @Test("Stopping an adopted resolver signals it by pid")
    func adoptedIsStoppedByPID() async {
        let host = FakeResolverHost()
        await host.setAdoptable(AdoptableResolver(pid: 4242))
        let supervisor = supervisor(host: host)

        await supervisor.reconcile(request([a]))
        await supervisor.reconcile(request([]))
        #expect(await host.terminatedPIDs() == [4242])
        #expect(await host.removed() == 1)
    }

    @Test("An adopted pid that has since died is restarted")
    func deadAdoptedIsRestarted() async {
        let host = FakeResolverHost()
        await host.setAdoptable(AdoptableResolver(pid: 4242))
        await host.setDead(pids: [4242])
        let supervisor = supervisor(host: host)

        await supervisor.reconcile(request([a]))
        #expect(await host.spawned() == 1)
    }

    // MARK: - Rendering

    @Test("An unchanged network is not re-rendered on every sync")
    func renderIsSkippedWhenInputsAreUnchanged() async {
        // A zone's records span every VM on every attached network fleet-wide,
        // so the render's cost grows with the cluster rather than with this
        // host — and the overwhelmingly common outcome is a result thrown away.
        let host = FakeResolverHost()
        let supervisor = supervisor(host: host)
        let zone = DesiredDNSZone(
            zoneId: UUID(), zoneName: "corp.example.com", networkIds: [a],
            records: [DesiredDNSRecord(name: "vm.corp.example.com", type: "A", values: ["10.0.0.5"])],
            recordsHash: "hash-one")
        let request = zoned(zone)

        await supervisor.reconcile(request)
        await supervisor.reconcile(request)
        #expect(await host.written() == 1, "an unchanged rendering must not be rewritten")
    }

    @Test("A record edit is re-rendered and written through")
    func renderFollowsTheRecordsHash() async {
        let host = FakeResolverHost()
        let supervisor = supervisor(host: host)
        func request(address: String, hash: String) -> ResolverRenderRequest {
            let zone = DesiredDNSZone(
                zoneId: UUID(uuidString: "11111111-1111-1111-1111-111111111111")!,
                zoneName: "corp.example.com", networkIds: [a],
                records: [
                    DesiredDNSRecord(name: "vm.corp.example.com", type: "A", values: [address])
                ],
                recordsHash: hash)
            return zoned(zone)
        }
        await supervisor.reconcile(request(address: "10.0.0.5", hash: "one"))
        await supervisor.reconcile(request(address: "10.0.0.6", hash: "two"))
        #expect(await host.written() == 2)
    }

    @Test("A moved hash whose records render identically costs a render but no write")
    func identicalRenderingIsNotRewritten() async {
        // The two skips are layered and independent: `renderKey` decides whether
        // to *build* the files, `configurationDigest` whether to *write* them. A
        // hash that moved without changing what this backend emits — a TTL-only
        // edit on a record type the zone file does not carry, say — should still
        // reach neither the disk nor CoreDNS's file watch.
        let host = FakeResolverHost()
        let supervisor = supervisor(host: host)
        func request(hash: String) -> ResolverRenderRequest {
            let zone = DesiredDNSZone(
                zoneId: UUID(uuidString: "11111111-1111-1111-1111-111111111111")!,
                zoneName: "corp.example.com", networkIds: [a],
                records: [
                    DesiredDNSRecord(name: "vm.corp.example.com", type: "A", values: ["10.0.0.5"])
                ],
                recordsHash: hash)
            return zoned(zone)
        }
        await supervisor.reconcile(request(hash: "one"))
        await supervisor.reconcile(request(hash: "two"))
        #expect(await host.written() == 1)
    }

    /// STR-501: `recordsHash` covers records only, so every empty zone carries
    /// the same one. The key has to tell them apart by identity and name.
    @Test("Renaming or swapping an empty zone moves the key")
    func renderFollowsEmptyZoneIdentity() async {
        let host = FakeResolverHost()
        let supervisor = supervisor(host: host)
        let first = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
        let second = UUID(uuidString: "22222222-2222-2222-2222-222222222222")!
        func request(_ zoneId: UUID, _ name: String) -> ResolverRenderRequest {
            zoned(DesiredDNSZone(zoneId: zoneId, zoneName: name, networkIds: [a], records: [], recordsHash: "empty"))
        }
        let original = request(first, "corp.example.com")
        #expect(original.renderKey == request(first, "corp.example.com").renderKey)
        #expect(original.renderKey != request(first, "lab.example.com").renderKey)
        #expect(original.renderKey != request(second, "corp.example.com").renderKey)

        await supervisor.reconcile(original)
        await supervisor.reconcile(request(first, "lab.example.com"))
        #expect(await host.written() == 2)
    }

    @Test("Turning NAT64 on or off or changing its prefix moves the key (#2277)")
    func renderFollowsTranslation() async throws {
        let host = FakeResolverHost()
        let supervisor = supervisor(host: host)
        func request(_ prefix: String?, translateAll: Bool = false) -> ResolverRenderRequest {
            var site = DesiredSiteUplink(type: .lan, gatewayCIDR: "192.0.2.1/24", addressPools: [], gatewayHosts: [])
            if let prefix {
                site.translation.prefix = prefix
                site.translation.synthesize = true
                site.translation.translateAll = translateAll
                site.translation.networks.values = [a.uuidString]
            }
            return ResolverRenderRequest(networks: [
                .init(
                    networkId: a, bindAddresses: ["fd00::1"], zones: [], upstreams: ["192.0.2.2"], searchDomain: nil,
                    dns64: .init(networkID: a, site: site))
            ])
        }
        let requests = [
            request(nil), request("64:ff9b::/96"), request("2001:db8:64::/96"),
            request("2001:db8:64::/96", translateAll: true), request(nil),
        ]
        for request in requests { await supervisor.reconcile(request) }
        #expect(await host.written() == requests.count)
    }

    @Test("An upstream change moves the key even with identical zones")
    func renderFollowsUpstreams() async {
        let host = FakeResolverHost()
        let supervisor = supervisor(host: host)
        await supervisor.reconcile(request([a], upstreams: ["1.1.1.1"]))
        await supervisor.reconcile(request([a], upstreams: ["9.9.9.9"]))
        #expect(await host.written() == 2)
    }
}

// MARK: - Test doubles

/// A clock the supervisor reads instead of the wall, so backoff and the
/// healthy-runtime floor can be crossed without sleeping.
final class TestClock: Sendable {
    private struct ScheduledRestart: Sendable {
        let deadline: Date
        let sequence: Int
        let operation: ResolverRestartScheduler.Operation
    }

    private struct State: Sendable {
        var current = Date(timeIntervalSince1970: 1_000_000)
        var nextSequence = 0
        var scheduled: [UUID: ScheduledRestart] = [:]
    }

    private let state = Mutex(State())

    var now: Date {
        state.withLock(\.current)
    }

    var restartScheduler: ResolverRestartScheduler {
        ResolverRestartScheduler { [self] deadline, operation in
            let id = UUID()
            self.state.withLock { state in
                state.nextSequence += 1
                state.scheduled[id] = ScheduledRestart(
                    deadline: deadline, sequence: state.nextSequence, operation: operation)
            }
            return { [weak self] in self?.cancel(id) }
        }
    }

    func scheduledCount() -> Int {
        state.withLock { $0.scheduled.count }
    }

    /// Move time, then await every restart whose fixed deadline was crossed.
    /// Running the callbacks inline makes the post-advance assertions exact.
    func advance(by seconds: TimeInterval) async {
        let due = state.withLock { state -> [ScheduledRestart] in
            state.current = state.current.addingTimeInterval(seconds)
            let due = state.scheduled.filter { $0.value.deadline <= state.current }
            for id in due.keys { state.scheduled.removeValue(forKey: id) }
            return due.values.sorted { $0.sequence < $1.sequence }
        }
        for restart in due { await restart.operation() }
    }

    private func cancel(_ id: UUID) {
        state.withLock { $0.scheduled[id] = nil }
    }
}

struct FakeHandle: ResolverHandle {
    let processIdentifier: Int32
    let host: FakeResolverHost

    var isRunning: Bool { host.processIsRunning() }
    var exitedAt: Date? { host.processExitedAt() }
    func terminate() async { await host.terminateHandle() }
}

private struct WriteRefused: Error {}

/// A `ResolverHosting` that records what it was asked to do.
///
/// A lock-guarded class rather than an actor: the protocol's `spawn` and
/// `isAlive` are synchronous, and an actor would have to bounce every one of
/// them through a `Task`, which reorders exactly the sequence these tests are
/// asserting.
final class FakeResolverHost: ResolverHosting, Sendable {
    private struct State {
        var writes = 0
        var spawns = 0
        var removals = 0
        var terminatedByHandle = 0
        var terminatedByPID: [Int32] = []
        var adoptableResolver: AdoptableResolver?
        var deadPIDs: Set<Int32> = []
        var refuseWrites = false
        var running = false
        var overlappingSpawns = 0
        var exitedAt: Date?
        var onExit: (@Sendable () async -> Void)?
        var nextPID: Int32 = 1000
        var clock: TestClock?
        var handovers: [Int32] = []
        var refuseHandovers = false
        var latest: TimeInterval?
        var claims = 0
        var deadline: TimeInterval?
        var stopsOnClaim = false
    }

    private let state = Mutex(State())

    /// The clock the supervisor reads, so a killed child's exit is stamped at
    /// the instant the test says it died rather than when it is noticed.
    // MARK: Observations

    func written() -> Int { state.withLock { $0.writes } }
    func spawned() -> Int { state.withLock { $0.spawns } }
    func removed() -> Int { state.withLock { $0.removals } }
    func terminatedHandles() -> Int { state.withLock { $0.terminatedByHandle } }
    func terminatedPIDs() -> [Int32] { state.withLock { $0.terminatedByPID } }
    func overlappingSpawns() -> Int { state.withLock { $0.overlappingSpawns } }
    func handedOver() -> [Int32] { state.withLock { $0.handovers } }
    func latestDeadline() -> TimeInterval? { state.withLock { $0.latest } }
    func claims() -> Int { state.withLock { $0.claims } }
    func setClock(_ clock: TestClock) { state.withLock { $0.clock = clock } }

    // MARK: Arrangement

    func failWrites(_ refuse: Bool) { state.withLock { $0.refuseWrites = refuse } }
    func refuseHandovers() { state.withLock { $0.refuseHandovers = true } }
    func setDeadline(_ deadline: TimeInterval) { state.withLock { $0.deadline = deadline } }
    /// As when the deadline passes just before the agent takes over.
    func stopAdoptableOnClaim() { state.withLock { $0.stopsOnClaim = true } }
    func setAdoptable(_ resolver: AdoptableResolver?) { state.withLock { $0.adoptableResolver = resolver } }
    func setDead(pids: Set<Int32>) { state.withLock { $0.deadPIDs = pids } }

    /// Kill the child, the way a CoreDNS that refuses its Corefile dies:
    /// cleanly forked, then gone a moment later. Awaiting the observer makes
    /// exit accounting deterministic without another reconciliation.
    func kill() async {
        let onExit = state.withLock { state -> (@Sendable () async -> Void)? in
            guard state.running else { return nil }
            state.running = false
            state.exitedAt = state.clock?.now ?? Date()
            let onExit = state.onExit
            state.onExit = nil
            return onExit
        }
        await onExit?()
    }

    func processIsRunning() -> Bool { state.withLock { $0.running } }
    func processExitedAt() -> Date? { state.withLock { $0.exitedAt } }

    func terminateHandle() async {
        let onExit = state.withLock { state -> (@Sendable () async -> Void)? in
            state.running = false
            state.terminatedByHandle += 1
            let onExit = state.onExit
            state.onExit = nil
            return onExit
        }
        await onExit?()
    }

    // MARK: ResolverHosting

    func writeConfiguration(_ resolver: DesiredResolver, root: String) throws {
        try state.withLock { state in
            if state.refuseWrites { throw WriteRefused() }
            state.writes += 1
        }
    }

    func removeConfiguration(root: String) { state.withLock { $0.removals += 1 } }

    func spawn(
        root: String, onExit: @escaping @Sendable () async -> Void
    ) throws -> any ResolverHandle {
        let pid: Int32 = state.withLock { state in
            state.nextPID += 1
            state.spawns += 1
            if state.running { state.overlappingSpawns += 1 }
            state.running = true
            state.exitedAt = nil
            state.onExit = onExit
            return state.nextPID
        }
        return FakeHandle(processIdentifier: pid, host: self)
    }

    func adoptable(root: String) -> AdoptableResolver? { state.withLock { $0.adoptableResolver } }

    func isAlive(pid: Int32, root: String) -> Bool { state.withLock { !$0.deadPIDs.contains(pid) } }

    func terminate(pid: Int32, root: String) async { state.withLock { $0.terminatedByPID.append(pid) } }

    func handOver(pid: Int32, root: String, latest: TimeInterval?) throws {
        try state.withLock { state in
            if state.refuseHandovers { throw ResolverHandoverError.notRecorded }
            state.handovers.append(pid)
            state.latest = latest
        }
    }

    func claim(root: String) -> TimeInterval? {
        state.withLock { state in
            state.claims += 1
            if state.stopsOnClaim { state.adoptableResolver = nil }
            return state.deadline
        }
    }
}
