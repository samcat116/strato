import Foundation
import Testing

@testable import StratoAgentCore

@Suite("Process Runner Tests", .serialized)
struct ProcessRunnerTests {

    private let descriptorChildEnvironmentKey =
        "STRATO_PROCESS_RUNNER_DESCRIPTOR_STRESS_SCENARIO"
    private let commandDescriptorStressIterations = 1_200
    // Linux corelibs-foundation needs substantially longer to reap each
    // timed-out child. Fifty iterations still exceed the old two-FD leak's
    // allowance without making this suite take several minutes.
    private let timeoutDescriptorStressIterations = 50
    private let descriptorSampleInterval = 100
    private let descriptorAllowance = 64

    @Test("Captures exit status, stdout, and stderr")
    func capturesOutputAndStatus() async throws {
        let result = try await ProcessRunner.run(
            executableURL: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "echo out; echo err >&2; exit 3"]
        )
        #expect(result.terminationStatus == 3)
        let stdout = String(data: result.standardOutput, encoding: .utf8)
        let stderr = String(data: result.standardError, encoding: .utf8)
        #expect(stdout == "out\n")
        #expect(stderr == "err\n")
    }

    @Test("A cancelled caller still waits for the child to exit")
    func cancellationStillWaitsForExit() async throws {
        // The child closes both output streams immediately (so the drains
        // finish long before exit), then keeps running briefly. A cancelled
        // waiter that returned early would read `terminationStatus` while the
        // child is still alive — a trap on Linux, garbage elsewhere.
        let task = Task {
            try await ProcessRunner.run(
                executableURL: URL(fileURLWithPath: "/bin/sh"),
                arguments: ["-c", "exec 1>&- 2>&-; sleep 0.3; exit 7"]
            )
        }
        task.cancel()
        let result = try await task.value
        #expect(result.terminationStatus == 7)
    }

    @Test("Cancelling the reader of a quiet child stops the child", .timeLimit(.minutes(1)))
    func cancelledReaderStopsAQuietChild() async throws {
        let marker = FileManager.default.temporaryDirectory
            .appendingPathComponent("process-runner-reader-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: marker) }
        // The second child has closed its output, but is still running.
        for script in ["echo $$ > \(marker); exec sleep 600", "echo $$ > \(marker); exec sleep 600 >&- 2>&-"] {
            let reader = Task {
                try await ProcessRunner.runReading(
                    executableURL: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script],
                    stallTimeout: .seconds(600), chunkBytes: 1024
                ) { _ in }
            }
            var pid: Int32?
            while pid == nil {
                try await Task.sleep(for: .milliseconds(20))
                pid = (try? String(contentsOfFile: marker, encoding: .utf8)).flatMap {
                    Int32($0.trimmingCharacters(in: .whitespacesAndNewlines))
                }
            }
            reader.cancel()
            await #expect(throws: CancellationError.self) { try await reader.value }
            #expect(kill(try #require(pid), 0) != 0)
            try FileManager.default.removeItem(atPath: marker)
        }
    }

    @Test("A child that outlives its timeout is terminated and reported")
    func timeoutTerminatesAndThrows() async throws {
        // `waitForExit` deliberately ignores cancellation, so without the
        // watchdog this call would park for the full five minutes and no caller could
        // escape it (issue #428 review).
        let started = Date()
        await #expect(throws: ProcessTimedOutError.self) {
            try await ProcessRunner.run(
                executableURL: URL(fileURLWithPath: "/bin/sh"),
                arguments: ["-c", "exec sleep 300"],
                timeout: .milliseconds(200)
            )
        }
        let elapsed = Date().timeIntervalSince(started)
        #expect(elapsed < 120)
    }

    @Test("A child that finishes inside its timeout is unaffected")
    func timeoutDoesNotDisturbFastChildren() async throws {
        let result = try await ProcessRunner.run(
            executableURL: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "printf ok; exit 0"],
            timeout: .seconds(30)
        )
        #expect(result.terminationStatus == 0)
        let stdout = String(data: result.standardOutput, encoding: .utf8)
        #expect(stdout == "ok")
    }

    @Test("A bounded wait wakes on the exit signal instead of at the next poll")
    func boundedWaitWakesOnSignal() async {
        // Each command with a timeout ends in one of these waits, and attaching
        // one sandbox NIC runs about twenty of them in a row.
        var fastest = Duration.seconds(60)
        for _ in 0..<50 {
            let latch = ProcessRunner.ExitLatch()
            let signaler = Task {
                try? await Task.sleep(for: .milliseconds(1))
                latch.signal()
            }
            let waited = await ContinuousClock().measure { #expect(await latch.wait(upTo: .seconds(60))) }
            fastest = min(fastest, waited)
            await signaler.value
        }
        // Polling every 50 ms would need that long in every round. A loaded
        // machine only slows some of them.
        #expect(fastest < .milliseconds(40))
    }

    @Test("A bounded wait reports a signal that never comes, and one that already came")
    func boundedWaitReportsTheSignal() async {
        let latch = ProcessRunner.ExitLatch()
        #expect(await latch.wait(upTo: .zero) == false)
        #expect(await latch.wait(upTo: .milliseconds(20)) == false)
        latch.signal()
        #expect(await latch.wait(upTo: .zero))
        #expect(await latch.wait(upTo: .seconds(60)))
        await latch.wait()
    }

    @Test("One signal wakes every waiter", .timeLimit(.minutes(1)))
    func signalWakesEveryWaiter() async {
        let latch = ProcessRunner.ExitLatch()
        await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<8 { group.addTask { await latch.wait(upTo: .seconds(300)) } }
            group.addTask {
                await latch.wait()
                return true
            }
            group.addTask {
                try? await Task.sleep(for: .milliseconds(20))
                latch.signal()
                return true
            }
            for await signaled in group { #expect(signaled) }
        }
    }

    @Test("A cancelled caller keeps the whole budget of a bounded wait")
    func cancelledBoundedWaitKeepsItsBudget() async {
        let latch = ProcessRunner.ExitLatch()
        let waiter = Task { await latch.wait(upTo: .seconds(60)) }
        waiter.cancel()
        try? await Task.sleep(for: .milliseconds(20))
        latch.signal()
        #expect(await waiter.value)
    }

    @Test("Stopping a child returns when it exits, not after the whole grace period")
    func terminateReturnsOnExit() async throws {
        // Exits by itself, because a child can inherit a signal mask that blocks SIGTERM.
        let child = try ProcessRunner.spawn(
            executableURL: URL(fileURLWithPath: "/bin/sleep"), arguments: ["1"])
        let clock = ContinuousClock()
        let elapsed = await clock.measure { await child.terminate(grace: .seconds(120)) }
        #expect(!child.isRunning)
        #expect(elapsed < .seconds(60))
    }

    @Test("Stopping a child that ignores SIGTERM kills it after the grace period", .timeLimit(.minutes(1)))
    func terminateEscalates() async throws {
        let ready = NSTemporaryDirectory() + "process-runner-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: ready) }
        let child = try ProcessRunner.spawn(
            executableURL: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "trap '' TERM; : > \"$0\"; while :; do sleep 0.1; done", ready])
        while !FileManager.default.fileExists(atPath: ready) { try await Task.sleep(for: .milliseconds(10)) }
        let clock = ContinuousClock()
        let elapsed = await clock.measure { await child.terminate(grace: .milliseconds(500)) }
        #expect(elapsed >= .milliseconds(500))
        while child.isRunning { try await Task.sleep(for: .milliseconds(10)) }
    }

    @Test("Quiet subprocess pipes do not starve another command's watchdog")
    func quietPipesDoNotStarveWatchdog() async throws {
        let pids = NSTemporaryDirectory() + "process-runner-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: pids) }
        let started = ContinuousClock.now
        try await withThrowingTaskGroup(of: Void.self) { group in
            // Unbounded callers must not occupy every global-queue worker:
            // Swift's sleep wakeups and the bounded caller need that queue too.
            for _ in 0..<32 {
                group.addTask {
                    _ = try await ProcessRunner.run(
                        executableURL: URL(fileURLWithPath: "/bin/sh"),
                        arguments: ["-c", "echo $$ >> \"$0\"; exec sleep 300", pids])
                }
            }
            group.addTask {
                try await Task.sleep(for: .milliseconds(500))
                await #expect(throws: ProcessTimedOutError.self) {
                    try await ProcessRunner.run(
                        executableURL: URL(fileURLWithPath: "/bin/sh"),
                        arguments: ["-c", "trap '' TERM; exec sleep 120"],
                        timeout: .milliseconds(100))
                }
                // Include the initial sleep: starving its wakeup is already a
                // failure, even if the subprocess launches quickly afterward.
                #expect(ContinuousClock.now - started < .seconds(120))
            }
            // The bounded one is the only one that ends by itself.
            try await group.next()
            var quiet: [Int32] = []
            while quiet.count < 32 {
                try await Task.sleep(for: .milliseconds(20))
                quiet = try String(contentsOfFile: pids, encoding: .utf8).split(separator: "\n").compactMap {
                    Int32($0)
                }
            }
            for pid in quiet { kill(pid, SIGKILL) }
            try await group.waitForAll()
        }
    }

    @Test("A child crossing the combined output ceiling is terminated")
    func outputLimitTerminatesAndThrows() async {
        await #expect(throws: ProcessRunnerError.self) {
            try await ProcessRunner.run(
                executableURL: URL(fileURLWithPath: "/bin/sh"),
                arguments: ["-c", "printf 12345; printf 67890 >&2"],
                timeout: .seconds(5),
                maxOutputBytes: 8)
        }
    }

    @Test("Repeated successful commands release their file descriptors")
    func successfulCommandsReleaseFileDescriptors() async throws {
        let scenario = "successful"
        if try await launchIsolatedDescriptorTestIfNeeded(
            scenario: scenario,
            filter: "ProcessRunnerTests.successfulCommandsReleaseFileDescriptors"
        ) {
            return
        }
        let baseline = try openFileDescriptorCount()

        for iteration in 0..<commandDescriptorStressIterations {
            let result = try await ProcessRunner.run(
                executableURL: URL(fileURLWithPath: "/bin/sh"),
                arguments: ["-c", "printf ok"]
            )
            #expect(result.terminationStatus == 0)
            try requireOpenFileDescriptorsRemainBounded(
                after: iteration, from: baseline)
        }

        try requireOpenFileDescriptorsRemainBounded(from: baseline)
        print(descriptorTestSentinel(for: scenario))
    }

    @Test("Repeated failed commands release their file descriptors")
    func failedCommandsReleaseFileDescriptors() async throws {
        let scenario = "failed"
        if try await launchIsolatedDescriptorTestIfNeeded(
            scenario: scenario,
            filter: "ProcessRunnerTests.failedCommandsReleaseFileDescriptors"
        ) {
            return
        }
        let baseline = try openFileDescriptorCount()

        for iteration in 0..<commandDescriptorStressIterations {
            let result = try await ProcessRunner.run(
                executableURL: URL(fileURLWithPath: "/bin/sh"),
                arguments: ["-c", "exit 1"]
            )
            #expect(result.terminationStatus == 1)
            try requireOpenFileDescriptorsRemainBounded(
                after: iteration, from: baseline)
        }

        try requireOpenFileDescriptorsRemainBounded(from: baseline)
        print(descriptorTestSentinel(for: scenario))
    }

    @Test("Repeated timed-out commands release their file descriptors")
    func timedOutCommandsReleaseFileDescriptors() async throws {
        let scenario = "timed-out"
        if try await launchIsolatedDescriptorTestIfNeeded(
            scenario: scenario,
            filter: "ProcessRunnerTests.timedOutCommandsReleaseFileDescriptors"
        ) {
            return
        }
        let baseline = try openFileDescriptorCount()

        for iteration in 0..<timeoutDescriptorStressIterations {
            await #expect(throws: ProcessTimedOutError.self) {
                try await ProcessRunner.run(
                    executableURL: URL(fileURLWithPath: "/bin/sh"),
                    arguments: ["-c", "exec >/dev/null 2>&1; exec sleep 60"],
                    timeout: .milliseconds(5)
                )
            }
            try requireOpenFileDescriptorsRemainBounded(
                after: iteration, from: baseline)
        }

        try requireOpenFileDescriptorsRemainBounded(from: baseline)
        print(descriptorTestSentinel(for: scenario))
    }

    /// Descriptor counts are process-wide. The agent suite runs in parallel,
    /// so each stress scenario re-executes only itself in a child test process
    /// where unrelated suites cannot move the baseline.
    private func launchIsolatedDescriptorTestIfNeeded(
        scenario: String,
        filter: String
    ) async throws -> Bool {
        if ProcessInfo.processInfo.environment[descriptorChildEnvironmentKey] == scenario {
            return false
        }

        var environment = ProcessInfo.processInfo.environment
        environment[descriptorChildEnvironmentKey] = scenario
        var arguments = Array(CommandLine.arguments.dropFirst())
        if let filterIndex = arguments.firstIndex(of: "--filter"),
            arguments.indices.contains(filterIndex + 1)
        {
            arguments[filterIndex + 1] = filter
        } else {
            arguments.append(contentsOf: ["--filter", filter])
        }
        let result = try await ProcessRunner.run(
            executableURL: URL(fileURLWithPath: CommandLine.arguments[0]),
            arguments: arguments,
            timeout: .seconds(300),
            environment: environment,
            maxOutputBytes: 1 << 20)
        let output = result.combinedOutput
        try #require(
            result.terminationStatus == 0,
            "isolated descriptor test failed: \(output)")
        try #require(
            output.contains(descriptorTestSentinel(for: scenario)),
            "isolated descriptor test did not execute: \(output)")
        return true
    }

    private func descriptorTestSentinel(for scenario: String) -> String {
        "STRATO_PROCESS_RUNNER_DESCRIPTOR_STRESS_PASSED_\(scenario)"
    }

    private func requireOpenFileDescriptorsRemainBounded(
        after iteration: Int? = nil,
        from baseline: Int
    ) throws {
        if let iteration, !(iteration + 1).isMultiple(of: descriptorSampleInterval) {
            return
        }
        let observed = try openFileDescriptorCount()
        try #require(
            observed <= baseline + descriptorAllowance,
            "open file descriptors grew from \(baseline) to \(observed)"
        )
    }

    private func openFileDescriptorCount() throws -> Int {
        #if os(Linux)
        let descriptorDirectory = "/proc/self/fd"
        #else
        let descriptorDirectory = "/dev/fd"
        #endif
        return try FileManager.default.contentsOfDirectory(atPath: descriptorDirectory).count
    }
}
