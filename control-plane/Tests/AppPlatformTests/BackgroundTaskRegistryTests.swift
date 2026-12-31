import NIOConcurrencyHelpers
import Testing
import Vapor

import AppTestSupport
@testable import App

/// Regression coverage for the shutdown teardown race that crashed CI's "Test
/// Control Plane" job with a nil unwrap in `Fluent/FluentProvider`.
///
/// Post-`202` completion work runs in `backgroundTasks.spawn` tasks that touch
/// `app.db`. At shutdown `BackgroundTaskLifecycle.drain` cancels tasks that
/// outlive its budget, then Vapor clears storage — after which any `app.db`
/// read force-unwraps nil. Cancellation is cooperative and plain Fluent awaits
/// do not throw on it, so a task parked in a slow query can survive the drain
/// and resume into that unwrap. The completion paths defend against it by
/// checking `Task.isCancelled` / reading through `Application.liveDB` before
/// each database access; these tests pin down the mechanism that makes that
/// defense sound.
@Suite("Background Task Registry", .postgresFixture)
struct BackgroundTaskRegistryTests {

    /// A one-shot signal usable in either direction between test and task.
    /// `wait()` never throws and never auto-resumes on cancellation, so it
    /// models a Fluent await that ignores cancellation.
    private actor Latch {
        private var isOpen = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func signal() {
            isOpen = true
            for waiter in waiters { waiter.resume() }
            waiters.removeAll()
        }

        func wait() async {
            if isOpen { return }
            await withCheckedContinuation { waiters.append($0) }
        }
    }

    @Test("drain cancels a parked task before it touches the database")
    func drainCancelsParkedTask() async {
        let registry = BackgroundTaskRegistry()
        let parked = Latch()  // task -> test: "I am parked"
        let release = Latch()  // test -> task: "resume now"
        let finished = Latch()  // task -> test: "my guard ran"
        let observedCancelled = NIOLockedValueBox(false)
        let touchedDatabase = NIOLockedValueBox(false)

        registry.spawn {
            // Park like a Fluent await that neither throws on cancellation nor
            // resumes itself — it unblocks only when the test releases it, by
            // which point the drain has already cancelled this task.
            await parked.signal()
            await release.wait()

            // This is exactly the guard the completion paths perform before
            // dereferencing `app.db`.
            if Task.isCancelled {
                observedCancelled.withLockedValue { $0 = true }
            } else {
                touchedDatabase.withLockedValue { $0 = true }
            }
            await finished.signal()
        }

        // Only drain once the task is genuinely parked, so the first poll times
        // out and drain proceeds to cancellation.
        await parked.wait()
        await registry.drain(timeout: .milliseconds(50), cancellationGrace: .milliseconds(50))

        // The parked task outlived the drain; release it so its guard runs.
        await release.signal()
        await finished.wait()

        #expect(observedCancelled.withLockedValue { $0 })
        #expect(!touchedDatabase.withLockedValue { $0 })
    }

    @Test("A task that starts after drain gave up is cancelled before its first step")
    func lateTaskStartsCancelled() async {
        let registry = BackgroundTaskRegistry()
        let release = Latch()
        registry.spawn { await release.wait() }
        await registry.drain(timeout: .milliseconds(20), cancellationGrace: .milliseconds(20))

        let started = NIOLockedValueBox(0)
        let tasks = (0..<50).map { _ in
            registry.spawn { if !Task.isCancelled { started.withLockedValue { $0 += 1 } } }
        }
        for task in tasks { await task.value }
        #expect(started.withLockedValue { $0 } == 0)
        await release.signal()
    }

    @Test("drain waits for tasks that finish within budget without cancelling")
    func drainWaitsForQuickTasks() async {
        let registry = BackgroundTaskRegistry()
        let ranToCompletion = NIOLockedValueBox(false)
        let done = Latch()

        registry.spawn {
            ranToCompletion.withLockedValue { $0 = true }
            await done.signal()
        }

        // The task has finished its work; the registry entry clears itself, so
        // drain returns on its first poll and never issues a cancel.
        await done.wait()
        await registry.drain()

        #expect(ranToCompletion.withLockedValue { $0 })
    }

    @Test("drain cancels a watch at once, and one that starts later too")
    func drainCancelsWatches() async {
        let registry = BackgroundTaskRegistry()
        let ends = NIOLockedValueBox(0)
        let watch: @Sendable () async -> Void = {
            do { try await Task.sleep(for: .seconds(60)) } catch { ends.withLockedValue { $0 += 1 } }
        }
        let stop = registry.watch(watch)
        _ = registry.watch(watch)
        stop()

        let duration = await ContinuousClock().measure { await registry.drain(timeout: .seconds(30)) }
        #expect(ends.withLockedValue { $0 } == 2)
        #expect(duration < .seconds(20))

        _ = registry.watch(watch)
        await registry.drain(timeout: .seconds(30))
        #expect(ends.withLockedValue { $0 } == 3)
    }

    /// The databases used to be closed before the drain, so whatever was still
    /// running when a control plane stopped crashed it (#2294).
    @Test("Shutdown drains tracked tasks before it closes the databases")
    func drainRunsBeforeDatabasesClose() async throws {
        let hadDatabase = NIOLockedValueBox<Bool?>(nil)
        try await withTestApp { app in
            app.backgroundTasks.spawn {
                try? await Task.sleep(for: .milliseconds(500))
                // `app.db` would end the test process here if it were gone.
                let database = app.databases.database(logger: app.logger, on: app.eventLoopGroup.any())
                hadDatabase.withLockedValue { $0 = database != nil }
            }
        }
        #expect(hadDatabase.withLockedValue { $0 } == true)
    }

    @Test("liveDB yields the database normally and nil inside a cancelled task")
    func liveDBReflectsCancellation() async throws {
        try await withTestApp { app in
            // Not cancelled: a usable Fluent handle.
            #expect(app.liveDB != nil)

            let started = Latch()
            let release = Latch()
            let sawNil = NIOLockedValueBox(false)

            let task = Task {
                await started.signal()
                await release.wait()
                sawNil.withLockedValue { $0 = (app.liveDB == nil) }
            }

            // Cancel before the task reads `liveDB`, so the read observes the
            // cancellation and returns nil — the signal completion paths use to
            // bail before a torn-down `app.db` unwrap.
            await started.wait()
            task.cancel()
            await release.signal()
            _ = await task.value

            #expect(sawNil.withLockedValue { $0 })
        }
    }
}
