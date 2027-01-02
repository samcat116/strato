import Foundation
import NIOConcurrencyHelpers
import StratoShared
import Testing
import Vapor

import AppTestSupport
@testable import App

/// Unit tests for `AgentLogIngestor`: the serial consumer must preserve
/// enqueue order (Loki rejects out-of-order entries per stream) and must
/// cache both positive and negative agent-ownership answers within the TTL
/// instead of issuing one database query per log line.
///
/// The ingestor's dependencies are injected closures, so these tests need no
/// application, database, or Loki.
@Suite("Agent Log Ingestor Tests")
struct AgentLogIngestorTests {

    private func makeMessage(sandboxId: String, line: String) -> SandboxLogMessage {
        SandboxLogMessage(sandboxId: sandboxId, stream: "stdout", message: line)
    }

    /// Answers a batch source by source, in order.
    private func oneByOne(
        _ owns: @escaping @Sendable (_ resourceID: String) -> Bool
    ) -> @Sendable ([AgentLogSource]) async throws -> Set<AgentLogSource> {
        { sources in Set(sources.filter { owns($0.resourceID) }) }
    }

    /// Poll until `condition` holds; returns whether it did before timeout.
    private func poll(
        timeout: Duration = .seconds(10),
        until condition: @escaping @Sendable () -> Bool
    ) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while clock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return condition()
    }

    @Test("Ownership answers are cached within the TTL, both positive and negative")
    func cachesOwnershipAnswers() async throws {
        let checks = NIOLockedValueBox<[String]>([])
        let pushedCount = NIOLockedValueBox<Int>(0)
        let ingestor = SandboxLogIngestor(
            logger: Logger(label: "test"),
            checkOwnership: oneByOne { sandboxId in
                checks.withLockedValue { $0.append(sandboxId) }
                return sandboxId == "owned"
            },
            push: { messages in
                pushedCount.withLockedValue { $0 += messages.count }
            }
        )

        // Interleave lines for an owned sandbox and a spoofed one; end on an
        // owned line so the push count tells us the spoofed entries before it
        // were processed too.
        for _ in 0..<5 {
            ingestor.enqueue(makeMessage(sandboxId: "spoofed", line: "x"), fromAgentKey: agentKey("agent-a"))
            ingestor.enqueue(makeMessage(sandboxId: "owned", line: "x"), fromAgentKey: agentKey("agent-a"))
        }

        let drained = await poll { pushedCount.withLockedValue { $0 } == 5 }
        #expect(drained == true)

        // One database consultation per sandbox/agent pair; the rest served
        // from cache. Negative answers never reach the push closure.
        let consulted = checks.withLockedValue { $0 }
        #expect(consulted == ["spoofed", "owned"])
        let pushes = pushedCount.withLockedValue { $0 }
        #expect(pushes == 5)
        ingestor.shutdown()
    }

    @Test("Ownership is re-checked once the TTL elapses")
    func recheckAfterTTL() async throws {
        let currentNow = NIOLockedValueBox<Date>(Date())
        let checkCount = NIOLockedValueBox<Int>(0)
        let pushedCount = NIOLockedValueBox<Int>(0)
        let ingestor = SandboxLogIngestor(
            logger: Logger(label: "test"),
            now: { currentNow.withLockedValue { $0 } },
            checkOwnership: oneByOne { _ in
                checkCount.withLockedValue { $0 += 1 }
                return true
            },
            push: { messages in
                pushedCount.withLockedValue { $0 += messages.count }
            }
        )

        ingestor.enqueue(makeMessage(sandboxId: "sandbox-1", line: "a"), fromAgentKey: agentKey("agent-a"))
        ingestor.enqueue(makeMessage(sandboxId: "sandbox-1", line: "b"), fromAgentKey: agentKey("agent-a"))
        let firstDrain = await poll { pushedCount.withLockedValue { $0 } == 2 }
        #expect(firstDrain == true)
        let checksWithinTTL = checkCount.withLockedValue { $0 }
        #expect(checksWithinTTL == 1)

        // Advance the injected clock past the TTL: the next line must consult
        // the ownership check again.
        currentNow.withLockedValue { $0 = $0.addingTimeInterval(SandboxLogIngestor.ownershipTTL + 1) }
        ingestor.enqueue(makeMessage(sandboxId: "sandbox-1", line: "c"), fromAgentKey: agentKey("agent-a"))
        let secondDrain = await poll { pushedCount.withLockedValue { $0 } == 3 }
        #expect(secondDrain == true)
        let checksAfterTTL = checkCount.withLockedValue { $0 }
        #expect(checksAfterTTL == 2)
        ingestor.shutdown()
    }

    /// The VM console path (issue #698) used to issue one `VM.find` per log
    /// line; it now shares the sandbox pipeline, so a chatty guest costs one
    /// ownership query per (vm, agent) per TTL and spoofed lines still drop.
    @Test("VM log lines share the cached ownership check")
    func vmLogsCacheOwnership() async throws {
        let checks = NIOLockedValueBox<[String]>([])
        let pushed = NIOLockedValueBox<[String]>([])
        let ingestor = VMLogIngestor(
            logger: Logger(label: "test"),
            checkOwnership: oneByOne { vmId in
                checks.withLockedValue { $0.append(vmId) }
                return vmId == "owned"
            },
            push: { message in
                pushed.withLockedValue { $0.append(contentsOf: message.map(\.message)) }
            }
        )

        func makeVMMessage(vmId: String, line: String) -> VMLogMessage {
            VMLogMessage(
                vmId: vmId, level: .info, source: .agent, eventType: .operation, message: line)
        }

        for index in 0..<50 {
            ingestor.enqueue(makeVMMessage(vmId: "spoofed", line: "drop"), fromAgentKey: agentKey("agent-a"))
            ingestor.enqueue(makeVMMessage(vmId: "owned", line: "line-\(index)"), fromAgentKey: agentKey("agent-a"))
        }

        let drained = await poll { pushed.withLockedValue { $0.count } == 50 }
        #expect(drained == true)

        // One query per (vm, agent) pair regardless of line rate, and the
        // consumer preserved enqueue order for the owned VM's stream.
        let consulted = checks.withLockedValue { $0 }
        #expect(consulted == ["spoofed", "owned"])
        let lines = pushed.withLockedValue { $0 }
        #expect(lines == (0..<50).map { "line-\($0)" })
        ingestor.shutdown()
    }
    @Test("Hung delivery stays bounded, sheds oldest, batches followers and cancels at shutdown")
    func slowConsumer() async throws {
        let batches = NIOLockedValueBox<[[String]]>([])
        let release = NIOLockedValueBox(false)
        let ingestor = SandboxLogIngestor(
            logger: Logger(label: "test"), bufferLimitBytes: 4096, batchInterval: .zero,
            checkOwnership: { Set($0) },
            push: { messages in
                let first = batches.withLockedValue { batches in
                    batches.append(messages.map(\.message))
                    return batches.count == 1
                }
                if first {
                    while !release.withLockedValue({ $0 }) { try await Task.sleep(for: .milliseconds(5)) }
                }
            }
        )
        ingestor.enqueue(makeMessage(sandboxId: "s", line: "initial"), fromAgentKey: "a")
        #expect(await poll { batches.withLockedValue { $0.count == 1 } })
        for index in 0..<100_000 {
            ingestor.enqueue(makeMessage(sandboxId: "s", line: "line-\(index)"), fromAgentKey: "a")
        }
        let snapshot = ingestor.queueSnapshot
        #expect(snapshot.bytes <= 4096)
        #expect(snapshot.count < 32)
        #expect(snapshot.dropped > 99_900)
        release.withLockedValue { $0 = true }
        #expect(await poll { batches.withLockedValue { $0.count == 2 } })
        let followers = batches.withLockedValue { $0[1] }
        #expect(followers == (100_000 - snapshot.count..<100_000).map { "line-\($0)" })
        ingestor.shutdown()
        #expect(ingestor.queueSnapshot.bytes == 0)
    }

    @Test("Shutdown cancels an active push and releases all pending lines")
    func cancelsStalledPush() async {
        let started = NIOLockedValueBox(false)
        let cancelled = NIOLockedValueBox(false)
        let ingestor = SandboxLogIngestor(
            logger: Logger(label: "test"), batchInterval: .zero,
            checkOwnership: { Set($0) },
            push: { _ in
                started.withLockedValue { $0 = true }
                defer { cancelled.withLockedValue { $0 = Task.isCancelled } }
                try await Task.sleep(for: .seconds(300))
            }
        )
        ingestor.enqueue(makeMessage(sandboxId: "s", line: "initial"), fromAgentKey: "a")
        #expect(await poll { started.withLockedValue { $0 } })
        for _ in 0..<1000 { ingestor.enqueue(makeMessage(sandboxId: "s", line: "pending"), fromAgentKey: "a") }
        ingestor.shutdown()
        #expect(ingestor.queueSnapshot.count == 0)
        #expect(await poll { cancelled.withLockedValue { $0 } })
    }

    @Test("Cached unowned lines never occupy the queue while Loki is stalled")
    func earlyOwnershipRejection() async {
        let checked = NIOLockedValueBox(false)
        let started = NIOLockedValueBox(false)
        let ingestor = SandboxLogIngestor(
            logger: Logger(label: "test"), batchInterval: .zero,
            checkOwnership: oneByOne { resource in
                if resource == "spoofed" { checked.withLockedValue { $0 = true }; return false }
                return true
            },
            push: { _ in
                started.withLockedValue { $0 = true }
                try await Task.sleep(for: .seconds(300))
            }
        )
        ingestor.enqueue(makeMessage(sandboxId: "spoofed", line: "x"), fromAgentKey: "a")
        ingestor.enqueue(makeMessage(sandboxId: "owned", line: "x"), fromAgentKey: "a")
        #expect(await poll { checked.withLockedValue { $0 } && started.withLockedValue { $0 } })
        for _ in 0..<10_000 { ingestor.enqueue(makeMessage(sandboxId: "spoofed", line: "x"), fromAgentKey: "a") }
        #expect(ingestor.queueSnapshot.count == 0)
        #expect(ingestor.queueSnapshot.dropped == 0)
        ingestor.shutdown()
    }

    @Test("Loki outage sheds immediately and allows one serial recovery probe per window")
    func circuitBreaker() async {
        struct Failed: Error {}
        let clock = NIOLockedValueBox(Date())
        let pushes = NIOLockedValueBox(0)
        let ingestor = SandboxLogIngestor(
            logger: Logger(label: "test"), now: { clock.withLockedValue { $0 } }, batchInterval: .zero,
            checkOwnership: { Set($0) },
            push: { _ in
                let attempt = pushes.withLockedValue {
                    $0 += 1; return $0
                }
                if attempt < 3 { throw Failed() }
            }
        )
        ingestor.enqueue(makeMessage(sandboxId: "s", line: "fails"), fromAgentKey: "a")
        #expect(await poll { ingestor.isCircuitOpen })
        for _ in 0..<10_000 { ingestor.enqueue(makeMessage(sandboxId: "s", line: "drop"), fromAgentKey: "a") }
        #expect(pushes.withLockedValue { $0 } == 1)
        #expect(ingestor.queueSnapshot.count == 0)
        clock.withLockedValue { $0 = $0.addingTimeInterval(31) }
        ingestor.enqueue(makeMessage(sandboxId: "s", line: "probe"), fromAgentKey: "a")
        #expect(await poll { pushes.withLockedValue { $0 == 2 } && ingestor.isCircuitOpen })
        clock.withLockedValue { $0 = $0.addingTimeInterval(31) }
        ingestor.enqueue(makeMessage(sandboxId: "s", line: "recovers"), fromAgentKey: "a")
        #expect(await poll { pushes.withLockedValue { $0 == 3 } && !ingestor.isCircuitOpen })
        ingestor.enqueue(makeMessage(sandboxId: "s", line: "healthy"), fromAgentKey: "a")
        #expect(await poll { pushes.withLockedValue { $0 == 4 } })
        ingestor.shutdown()
    }

    @Test("Time flush batches sparse entries, size flush leaves a bounded active batch")
    func batchesBySizeAndTime() async {
        let batches = NIOLockedValueBox<[[String]]>([])
        let ingestor = SandboxLogIngestor(
            logger: Logger(label: "test"), batchInterval: .milliseconds(100),
            checkOwnership: { Set($0) },
            push: { messages in batches.withLockedValue { $0.append(messages.map(\.message)) } }
        )
        for index in 0..<300 { ingestor.enqueue(makeMessage(sandboxId: "s", line: "\(index)"), fromAgentKey: "a") }
        #expect(await poll { batches.withLockedValue { $0.flatMap { $0 }.count == 300 } })
        #expect(batches.withLockedValue { $0.map(\.count) } == [256, 44])
        #expect(batches.withLockedValue { $0.flatMap { $0 } } == (0..<300).map(String.init))
        ingestor.shutdown()
    }

    @Test("All retained strings count toward the queue budget, including request IDs")
    func requestIDBudget() async {
        let checks = NIOLockedValueBox(0)
        let ingestor = SandboxLogIngestor(
            logger: Logger(label: "test"), bufferLimitBytes: 1024,
            checkOwnership: oneByOne { _ in
                checks.withLockedValue { $0 += 1 }; return true
            },
            push: { _ in Issue.record("Oversize message reached Loki") }
        )
        ingestor.enqueue(
            SandboxLogMessage(
                requestId: String(repeating: "x", count: 2048), sandboxId: "s", stream: "stdout", message: "x"),
            fromAgentKey: "a")
        #expect(ingestor.queueSnapshot.count == 0)
        #expect(ingestor.queueSnapshot.dropped == 1)
        ingestor.enqueue(makeMessage(sandboxId: String(repeating: "x", count: 1024), line: "x"), fromAgentKey: "a")
        #expect(ingestor.queueSnapshot.count == 0)
        #expect(checks.withLockedValue { $0 } == 0)
        ingestor.shutdown()
    }

    @Test("A few more sources than the cache holds don't empty it on every pass")
    func cyclingPastTheCacheLimit() async {
        let now = Date()
        let calls = NIOLockedValueBox<[Int]>([])
        let pushes = NIOLockedValueBox<[String]>([])
        let ingestor = SandboxLogIngestor(
            logger: Logger(label: "test"), now: { now }, batchInterval: .zero,
            checkOwnership: { sources in
                calls.withLockedValue { $0.append(sources.count) }
                return Set(sources)
            },
            push: { messages in pushes.withLockedValue { $0.append(contentsOf: messages.map(\.message)) } }
        )
        let sources = LogOwnershipCache.capacity + 1
        var sent: [String] = []
        func pass(_ number: Int) async {
            for index in 0..<sources {
                sent.append("\(number)-\(index)")
                ingestor.enqueue(makeMessage(sandboxId: "s\(index)", line: sent[sent.count - 1]), fromAgentKey: "a")
            }
            let expected = sent.count
            #expect(await poll { pushes.withLockedValue { $0.count } == expected })
        }

        await pass(0)
        let firstPass = calls.withLockedValue { $0.reduce(0, +) }
        #expect(firstPass == sources)
        calls.withLockedValue { $0 = [] }
        for number in 1...10 { await pass(number) }

        // Two a pass on average. Emptying the cache, or evicting the oldest
        // entry, would ask about all of them again each time.
        let laterPasses = calls.withLockedValue { $0.reduce(0, +) }
        #expect(laterPasses < 200)
        #expect(pushes.withLockedValue { $0 } == sent)
        #expect(ingestor.queueSnapshot.dropped == 0)
        ingestor.shutdown()
    }

    @Test("A full ownership cache replaces one entry, an expired one if it finds any")
    func cacheReplacesOneEntry() {
        let now = Date()
        func source(_ index: Int) -> AgentLogSource { AgentLogSource(resourceID: "s\(index)", agentKey: "a") }
        var cache = LogOwnershipCache()
        for index in 0..<LogOwnershipCache.capacity {
            cache.store(true, for: source(index), now: now, expiresAt: now.addingTimeInterval(30))
        }
        cache.store(false, for: source(-1), now: now, expiresAt: now.addingTimeInterval(60))
        #expect(cache.count == LogOwnershipCache.capacity)
        #expect(cache.owned(source(-1), now: now) == false)
        let kept = (0..<LogOwnershipCache.capacity).filter { cache.owned(source($0), now: now) == true }
        #expect(kept.count == LogOwnershipCache.capacity - 1)

        // The first entries are expired now, so the live one isn't a victim.
        let later = now.addingTimeInterval(31)
        for index in 0..<500 {
            cache.store(true, for: source(10_000 + index), now: later, expiresAt: later.addingTimeInterval(30))
        }
        #expect(cache.count == LogOwnershipCache.capacity)
        #expect(cache.owned(source(-1), now: later) == false)
        let added = (0..<500).filter { cache.owned(source(10_000 + $0), now: later) == true }
        #expect(added.count == 500)
    }

    @Test("One check covers every unknown source of a batch")
    func batchesOwnershipChecks() async {
        let calls = NIOLockedValueBox<[[String]]>([])
        let pushed = NIOLockedValueBox<[String]>([])
        let ingestor = SandboxLogIngestor(
            logger: Logger(label: "test"),
            checkOwnership: { sources in
                calls.withLockedValue { $0.append(sources.map(\.resourceID)) }
                return Set(sources.filter { $0.resourceID != "s3" })
            },
            push: { messages in pushed.withLockedValue { $0.append(contentsOf: messages.map(\.message)) } }
        )
        for index in 0..<100 {
            ingestor.enqueue(makeMessage(sandboxId: "s\(index % 50)", line: "\(index)"), fromAgentKey: "a")
        }
        #expect(await poll { pushed.withLockedValue { $0.count } == 98 })
        let checks = calls.withLockedValue { $0 }
        let everySource = (0..<50).map { "s\($0)" }
        #expect(Array(checks.joined()) == everySource)
        #expect(checks.count <= 2)
        let admitted = (0..<100).filter { $0 % 50 != 3 }.map { "\($0)" }
        let lines = pushed.withLockedValue { $0 }
        #expect(lines == admitted)
        ingestor.shutdown()
    }

    @Test("A failed check drops only the lines it was for, and isn't remembered as an answer")
    func failedCheckIsNotCached() async {
        struct Failed: Error {}
        let failing = NIOLockedValueBox(false)
        let failures = NIOLockedValueBox(0)
        let pushed = NIOLockedValueBox<[String]>([])
        let ingestor = SandboxLogIngestor(
            logger: Logger(label: "test"),
            checkOwnership: { sources in
                if failing.withLockedValue({ $0 }) {
                    failures.withLockedValue { $0 += 1 }
                    throw Failed()
                }
                return Set(sources)
            },
            push: { messages in pushed.withLockedValue { $0.append(contentsOf: messages.map(\.message)) } }
        )
        ingestor.enqueue(makeMessage(sandboxId: "known", line: "1"), fromAgentKey: "a")
        #expect(await poll { pushed.withLockedValue { $0 } == ["1"] })
        failing.withLockedValue { $0 = true }
        ingestor.enqueue(makeMessage(sandboxId: "new", line: "lost"), fromAgentKey: "a")
        ingestor.enqueue(makeMessage(sandboxId: "known", line: "2"), fromAgentKey: "a")
        #expect(await poll { pushed.withLockedValue { $0 } == ["1", "2"] && failures.withLockedValue { $0 } > 0 })
        failing.withLockedValue { $0 = false }
        ingestor.enqueue(makeMessage(sandboxId: "new", line: "3"), fromAgentKey: "a")
        #expect(await poll { pushed.withLockedValue { $0 } == ["1", "2", "3"] })
        ingestor.shutdown()
    }

    @Test("A cached answer that expires during a slow check is asked for again")
    func expiryDuringSlowCheck() async {
        let clock = NIOLockedValueBox(Date())
        let moved = NIOLockedValueBox(false)
        let calls = NIOLockedValueBox<[[String]]>([])
        let pushed = NIOLockedValueBox<[String]>([])
        let ingestor = SandboxLogIngestor(
            logger: Logger(label: "test"), now: { clock.withLockedValue { $0 } },
            checkOwnership: { sources in
                calls.withLockedValue { $0.append(sources.map(\.resourceID)) }
                if sources.contains(where: { $0.resourceID == "new" }) {
                    // The sandbox moves to another agent while this one waits.
                    moved.withLockedValue { $0 = true }
                    clock.withLockedValue { $0 = $0.addingTimeInterval(SandboxLogIngestor.ownershipTTL + 1) }
                    return Set(sources)
                }
                return moved.withLockedValue { $0 } ? [] : Set(sources)
            },
            push: { messages in pushed.withLockedValue { $0.append(contentsOf: messages.map(\.message)) } }
        )
        ingestor.enqueue(makeMessage(sandboxId: "moving", line: "before"), fromAgentKey: "a")
        #expect(await poll { pushed.withLockedValue { $0 } == ["before"] })
        ingestor.enqueue(makeMessage(sandboxId: "new", line: "new"), fromAgentKey: "a")
        ingestor.enqueue(makeMessage(sandboxId: "moving", line: "after"), fromAgentKey: "a")
        #expect(await poll { pushed.withLockedValue { $0.count } == 2 && calls.withLockedValue { $0.count } == 3 })
        #expect(calls.withLockedValue { $0 } == [["moving"], ["new"], ["moving"]])
        #expect(pushed.withLockedValue { $0 } == ["before", "new"])
        ingestor.shutdown()
    }

    @Test("A cached answer that expires during a check that fails isn't used any more")
    func expiryDuringFailedCheck() async {
        struct Failed: Error {}
        let clock = NIOLockedValueBox(Date())
        let pushed = NIOLockedValueBox<[String]>([])
        let ingestor = SandboxLogIngestor(
            logger: Logger(label: "test"), now: { clock.withLockedValue { $0 } },
            checkOwnership: { sources in
                guard sources.contains(where: { $0.resourceID == "new" }) else { return Set(sources) }
                clock.withLockedValue { $0 = $0.addingTimeInterval(SandboxLogIngestor.ownershipTTL + 1) }
                throw Failed()
            },
            push: { messages in pushed.withLockedValue { $0.append(contentsOf: messages.map(\.message)) } }
        )
        ingestor.enqueue(makeMessage(sandboxId: "known", line: "before"), fromAgentKey: "a")
        #expect(await poll { pushed.withLockedValue { $0 } == ["before"] })
        let start = clock.withLockedValue { $0 }
        ingestor.enqueue(makeMessage(sandboxId: "new", line: "lost"), fromAgentKey: "a")
        ingestor.enqueue(makeMessage(sandboxId: "known", line: "expired"), fromAgentKey: "a")
        #expect(await poll { clock.withLockedValue { $0 } > start && ingestor.queueSnapshot.count == 0 })
        // A later line is asked about again, and nothing was pushed before it.
        ingestor.enqueue(makeMessage(sandboxId: "known", line: "after"), fromAgentKey: "a")
        #expect(await poll { pushed.withLockedValue { $0.contains("after") } })
        #expect(pushed.withLockedValue { $0 } == ["before", "after"])
        ingestor.shutdown()
    }

    @Test("A hung check keeps the queue bounded and ends at shutdown")
    func hungCheck() async {
        let started = NIOLockedValueBox(false)
        let cancelled = NIOLockedValueBox(false)
        let ingestor = SandboxLogIngestor(
            logger: Logger(label: "test"), bufferLimitBytes: 4096, batchInterval: .zero,
            checkOwnership: { _ in
                started.withLockedValue { $0 = true }
                defer { cancelled.withLockedValue { $0 = Task.isCancelled } }
                try await Task.sleep(for: .seconds(300))
                return []
            },
            push: { _ in Issue.record("An unchecked line reached Loki") }
        )
        ingestor.enqueue(makeMessage(sandboxId: "s", line: "initial"), fromAgentKey: "a")
        #expect(await poll { started.withLockedValue { $0 } })
        // Enqueueing never waits for the check, or this would not finish.
        for index in 0..<10_000 {
            ingestor.enqueue(makeMessage(sandboxId: "s\(index)", line: "x"), fromAgentKey: "a")
        }
        #expect(ingestor.queueSnapshot.bytes <= 4096)
        ingestor.shutdown()
        #expect(ingestor.queueSnapshot.count == 0)
        #expect(await poll { cancelled.withLockedValue { $0 } })
    }
}
