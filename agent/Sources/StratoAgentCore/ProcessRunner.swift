import Foundation
import Synchronization

#if os(Linux)
import Glibc
#else
import Darwin
#endif

/// Result of running a subprocess to completion.
public struct ProcessResult: Sendable {
    public let terminationStatus: Int32
    public let standardOutput: Data
    public let standardError: Data

    public init(terminationStatus: Int32, standardOutput: Data, standardError: Data) {
        self.terminationStatus = terminationStatus
        self.standardOutput = standardOutput
        self.standardError = standardError
    }

    /// stdout and stderr decoded and concatenated — convenient for building
    /// human-readable error messages where the two streams were previously
    /// merged into a single pipe.
    public var combinedOutput: String {
        let out = String(data: standardOutput, encoding: .utf8) ?? ""
        let err = String(data: standardError, encoding: .utf8) ?? ""
        return out + err
    }
}

public enum ProcessRunnerError: Error, CustomStringConvertible {
    /// A streamed subprocess wrote more than the caller's byte ceiling and was
    /// terminated. Used to stop a decompression bomb from filling the host disk.
    case outputLimitExceeded(limit: Int)

    public var description: String {
        switch self {
        case .outputLimitExceeded(let limit):
            return "process output exceeded the \(limit)-byte limit and was terminated"
        }
    }
}

/// Thrown when a `run(executableURL:arguments:timeout:)` budget expires. The
/// watchdog escalates from SIGTERM to SIGKILL and bounds exit observation.
/// This error does not prove that descendants stopped using staging files.
public struct ProcessTimedOutError: Error, CustomStringConvertible, Sendable {
    public let executable: String
    public let timeout: Duration
    /// Whether the child itself was seen to exit after it was killed. That
    /// settles the matter only for a tool that starts no processes of its own.
    public var childExited = false

    public var description: String {
        "\(executable) did not exit within \(timeout)"
    }
}

/// Runs external commands without blocking the Swift concurrency cooperative
/// thread pool.
///
/// `Process.run()` + `waitUntilExit()` blocks the calling thread for the entire
/// lifetime of the subprocess. Doing that directly inside an `async` method ties
/// up a cooperative-pool thread, which can starve unrelated work. `ProcessRunner`
/// moves pipe draining onto dedicated dispatch queues and observes exit through the
/// process's `terminationHandler`, so `await`ing it suspends rather than blocks.
///
/// Exit is deliberately NOT observed via `waitUntilExit()`: on macOS
/// (reproducible with the Xcode 27.0 beta toolchain) it can block forever when
/// the child exits quickly — Foundation's internal event machinery reaps the
/// child, but the thread parked in `waitUntilExit()` misses its wakeup.
/// `terminationHandler` is driven by the same event that performs the reap, so
/// it cannot miss, provided it is installed before the process is launched.
public enum ProcessRunner {
    /// Launches `executableURL` with `arguments`, draining stdout and stderr, and
    /// returns once the process exits.
    ///
    /// stdout and stderr are drained concurrently (each from its own file
    /// descriptor), so a process that fills one stream while the other is idle
    /// cannot deadlock.
    ///
    /// `timeout` bounds the child's lifetime. It matters because `waitForExit`
    /// deliberately ignores cancellation, so without it a child that never
    /// exits parks this call forever — and callers on the agent's registration
    /// path have no other escape (issue #428 review). On expiry the child is
    /// sent SIGTERM and then SIGKILL. Pipe draining and exit observation have
    /// their own finite grace periods, since descendants can delay both;
    /// `ProcessTimedOutError` does not authorize reclaiming their staging. Nil means wait indefinitely, the
    /// behaviour every existing caller already relies on.
    ///
    /// `environment` replaces the child's entire environment when given; nil
    /// inherits this process's, which is what every caller that doesn't care
    /// wants. Callers that parse a tool's human-readable output pass a copy of
    /// the inherited environment with `LC_ALL=C` so a translated message cannot
    /// break the parse (see `LibvirtProbe`).
    public static func run(
        executableURL: URL,
        arguments: [String],
        timeout: Duration? = nil,
        environment: [String: String]? = nil
    ) async throws -> ProcessResult {
        try await run(
            executableURL: executableURL,
            arguments: arguments,
            timeout: timeout,
            environment: environment,
            maxOutputBytes: nil)
    }

    /// The bounded-output variant used for small host inspection commands.
    /// The ceiling is shared by stdout and stderr and enforced while draining,
    /// so a misbehaving command cannot grow the agent's memory without bound.
    public static func run(
        executableURL: URL,
        arguments: [String],
        timeout: Duration? = nil,
        environment: [String: String]? = nil,
        maxOutputBytes: Int?
    ) async throws -> ProcessResult {
        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments
        if let environment { process.environment = environment }

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        let stdoutHandle = stdoutPipe.fileHandleForReading
        let stderrHandle = stderrPipe.fileHandleForReading
        let stdoutWriter = stdoutPipe.fileHandleForWriting
        let stderrWriter = stderrPipe.fileHandleForWriting
        defer {
            try? stdoutHandle.close()
            try? stderrHandle.close()
            try? stdoutWriter.close()
            try? stderrWriter.close()
        }

        let exited = exitSignal(for: process)

        // `run()` only spawns the child and returns; it does not block for the
        // subprocess lifetime, so calling it inline is fine.
        try process.run()
        // The child inherited its own copies. This process only reads these
        // pipes, so retaining its writers would delay EOF after the child exits.
        try? stdoutWriter.close()
        try? stderrWriter.close()

        // Watchdog on the pid rather than the `Process` (which is not
        // Sendable). It re-checks the exit latch before signalling so a child
        // that finished while the budget was expiring is never killed by pid
        // after the kernel may have recycled it. SIGKILL follows SIGTERM so a
        // child that ignores the polite signal still can't park `waitForExit`,
        // which is not cancellation-aware.
        let exitDeadline = timeout.map { ContinuousClock.now + $0 + signalEscalationGrace + .seconds(3) }
        let expired = TimeoutFlag()
        let watchdog = timeout.map { budget -> Task<Void, Never> in
            let pid = process.processIdentifier
            return Task {
                try? await Task.sleep(for: budget)
                guard !Task.isCancelled, !exited.isSignaled else { return }
                expired.trip()
                await terminateProcess(pid: pid) { !exited.isSignaled }
            }
        }
        defer { watchdog?.cancel() }

        // Drain both streams concurrently before awaiting exit — a full pipe
        // buffer on either stream would otherwise stall the subprocess.
        //
        // The drains get their own deadline rather than relying on the child's
        // death to close the pipes: a *grandchild* inherits the write ends, so
        // killing the direct child does not necessarily produce EOF. Without
        // this, `/bin/sh script-that-runs-sleep-60` returns only when the
        // orphaned `sleep` exits — the timeout would appear to do nothing.
        let drainDeadline = timeout.map {
            Date().addingTimeInterval(
                Double($0.components.seconds) + Double($0.components.attoseconds) / 1e18 + drainGrace)
        }
        let outputBudget = maxOutputBytes.map(OutputBudget.init(limit:))
        let drainExpired = TimeoutFlag()
        let pid = process.processIdentifier
        let stdoutFD = stdoutHandle.fileDescriptor
        let stderrFD = stderrHandle.fileDescriptor
        async let stdoutData = drain(
            fd: stdoutFD, deadline: drainDeadline, outputBudget: outputBudget, processID: pid,
            processIsRunning: { !exited.isSignaled }, deadlineExceeded: drainExpired)
        async let stderrData = drain(
            fd: stderrFD, deadline: drainDeadline, outputBudget: outputBudget, processID: pid,
            processIsRunning: { !exited.isSignaled }, deadlineExceeded: drainExpired)

        let (out, err) = await (stdoutData, stderrData)

        if outputBudget?.isExceeded == true {
            _ = await exited.wait(upTo: exitObservationGrace)
            throw ProcessRunnerError.outputLimitExceeded(limit: maxOutputBytes ?? 0)
        }

        // The timed-out path must not wait unboundedly for the termination
        // handler. On Linux, corelibs-foundation detects exit through an
        // internal descriptor the child can pass on: a grandchild that
        // inherited it holds the handler hostage until *it* exits (observed:
        // `sh -c "sleep 60"` — sh dies to SIGKILL at once, but its handler
        // fires only when the orphaned sleep ends). This path throws without
        // ever reading `terminationStatus`, so it does not need the handler;
        // the bounded wait just keeps bookkeeping tidy when the kill worked.
        if expired.isTripped || drainExpired.isTripped, let timeout {
            await watchdog?.value
            let childExited = await exited.wait(upTo: exitObservationGrace)
            throw ProcessTimedOutError(
                executable: executableURL.lastPathComponent, timeout: timeout, childExited: childExited)
        }

        if let timeout, let exitDeadline {
            // Even EOF is not proof of exit: the child may close its streams,
            // and Foundation's exit handler can be delayed by descendants.
            let observed = await exited.wait(upTo: max(.zero, exitDeadline - ContinuousClock.now))
            if !observed {
                await watchdog?.value
                throw ProcessTimedOutError(executable: executableURL.lastPathComponent, timeout: timeout)
            }
        } else {
            await waitForExit(exited)
        }

        if expired.isTripped, let timeout {
            throw ProcessTimedOutError(
                executable: executableURL.lastPathComponent, timeout: timeout, childExited: true)
        }

        return ProcessResult(
            terminationStatus: process.terminationStatus,
            standardOutput: out,
            standardError: err
        )
    }

    /// Launches `executableURL` with stdin wired to `inputFile` and stdout to
    /// `outputFile` (created/truncated), so arbitrarily large streams never
    /// pass through this process's memory — used for filter-style tools like
    /// gzip/zstd. stderr is drained into the result for error messages;
    /// `standardOutput` in the result is always empty.
    public static func runStreaming(
        executableURL: URL,
        arguments: [String],
        inputFile: URL,
        outputFile: URL,
        maxOutputBytes: Int? = nil
    ) async throws -> ProcessResult {
        let inputHandle = try FileHandle(forReadingFrom: inputFile)
        defer { try? inputHandle.close() }
        FileManager.default.createFile(atPath: outputFile.path, contents: nil)
        let outputHandle = try FileHandle(forWritingTo: outputFile)
        defer { try? outputHandle.close() }

        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments
        process.standardInput = inputHandle
        process.standardOutput = outputHandle

        let stderrPipe = Pipe()
        process.standardError = stderrPipe
        let stderrHandle = stderrPipe.fileHandleForReading
        let stderrWriter = stderrPipe.fileHandleForWriting
        defer {
            try? stderrHandle.close()
            try? stderrWriter.close()
        }

        let exited = exitSignal(for: process)

        try process.run()
        try? stderrWriter.close()

        // Enforce an output ceiling by polling the growing output file and
        // terminating the subprocess if it blows past the limit. The stream
        // goes straight to the file (not through this process's memory), so the
        // size must be observed out of band. This is what stops a decompression
        // bomb — a tiny, digest-valid gzip/zstd layer expanding to fill the
        // host disk — since the ceiling can't be derived from the trusted input.
        let outputPath = outputFile.path
        let limitMonitor: Task<Bool, Never>? = maxOutputBytes.map { limit in
            Task {
                while process.isRunning {
                    // stat(2) rather than FileManager attributes: this is the
                    // enforcement point of a security control, and an NSNumber
                    // bridging cast that returns nil would silently disable the
                    // ceiling instead of failing loudly.
                    if let size = fileSize(atPath: outputPath), size > Int64(limit) {
                        await terminateProcess(
                            pid: process.processIdentifier,
                            grace: .milliseconds(500)
                        ) { process.isRunning }
                        return true
                    }
                    try? await Task.sleep(nanoseconds: 50_000_000)  // 50ms
                }
                return false
            }
        }

        let stderrFD = stderrHandle.fileDescriptor
        async let stderrData = drain(fd: stderrFD)

        let err = await stderrData
        await waitForExit(exited)

        var exceeded = await limitMonitor?.value == true
        // Terminal-exit race: the poller only observes a *running* process, so a
        // producer that crosses the ceiling and then exits within one poll
        // window is missed and its over-limit output would be accepted. Re-check
        // the final size once the process is gone to close that gap.
        if !exceeded, let limit = maxOutputBytes, let size = fileSize(atPath: outputPath),
            size > Int64(limit)
        {
            exceeded = true
        }
        if exceeded {
            try? FileManager.default.removeItem(atPath: outputPath)
            throw ProcessRunnerError.outputLimitExceeded(limit: maxOutputBytes ?? 0)
        }

        return ProcessResult(
            terminationStatus: process.terminationStatus,
            standardOutput: Data(),
            standardError: err
        )
    }

    /// Runs `executableURL` and passes its output to `consume` while it is being
    /// written, in pieces of up to `chunkBytes`, so that an output of any size
    /// takes no more memory than one piece. The child waits while `consume`
    /// works.
    ///
    /// There is no limit on the whole run, whose length depends on `consume`.
    /// Instead the child is stopped when it writes nothing for `stallTimeout`
    /// while its output is awaited. It is also stopped when `consume` throws or
    /// this task is cancelled.
    ///
    /// - Returns: the exit status and the end of what was written to stderr.
    public static func runReading(
        executableURL: URL,
        arguments: [String],
        stallTimeout: Duration,
        chunkBytes: Int,
        consume: (Data) async throws -> Void
    ) async throws -> ProcessResult {
        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        let output = stdoutPipe.fileHandleForReading
        let errors = stderrPipe.fileHandleForReading
        defer {
            try? output.close()
            try? errors.close()
        }
        let exited = exitSignal(for: process)
        try process.run()
        try? stdoutPipe.fileHandleForWriting.close()
        try? stderrPipe.fileHandleForWriting.close()

        let pid = process.processIdentifier
        // Drained separately, or a child with much to say on stderr would stop.
        let errorTail = OutputTail(limit: 64 << 10)
        let errorsFD = errors.fileDescriptor
        let errorsDrained = ExitLatch()
        DispatchQueue(label: "strato.process-runner.stderr").async {
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = read(errorsFD, &buffer, buffer.count)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { break }
                errorTail.append(buffer.prefix(count))
            }
            errorsDrained.signal()
        }

        do {
            let queue = DispatchQueue(label: "strato.process-runner.stdout")
            let outputFD = output.fileDescriptor
            while true {
                try Task.checkCancellation()
                let chunk = try await readChunk(
                    fd: outputFD, upTo: chunkBytes, stallTimeout: stallTimeout, queue: queue,
                    executable: executableURL.lastPathComponent)
                guard !chunk.isEmpty else { break }
                try await consume(chunk)
            }
            // The output has ended, so the child is about to exit.
            let deadline = ContinuousClock.now + stallTimeout
            while !exited.isSignaled {
                guard ContinuousClock.now < deadline else {
                    throw ProcessTimedOutError(executable: executableURL.lastPathComponent, timeout: stallTimeout)
                }
                try await Task.sleep(for: .milliseconds(20))
            }
        } catch {
            // In a task of its own, because in a cancelled one every wait ends
            // at once and the child would get no time to stop by itself.
            await Task {
                await terminateProcess(pid: pid) { !exited.isSignaled }
                _ = await exited.wait(upTo: exitObservationGrace)
                _ = await errorsDrained.wait(upTo: exitObservationGrace)
            }.value
            throw error
        }
        _ = await errorsDrained.wait(upTo: exitObservationGrace)
        return ProcessResult(
            terminationStatus: process.terminationStatus, standardOutput: Data(), standardError: errorTail.data)
    }

    /// Reads until `count` bytes or the end of the output, which returns less.
    /// Cancelling the task ends the wait within a moment.
    private static func readChunk(
        fd: Int32, upTo count: Int, stallTimeout: Duration, queue: DispatchQueue, executable: String
    ) async throws -> Data {
        let isCancelled = Mutex(false)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    var data = Data(count: count)
                    var received = 0
                    let failure = data.withUnsafeMutableBytes { buffer -> (any Error)? in
                        var deadline = ContinuousClock.now + stallTimeout
                        while received < count {
                            if isCancelled.withLock({ $0 }) { return CancellationError() }
                            guard ContinuousClock.now < deadline else {
                                return ProcessTimedOutError(executable: executable, timeout: stallTimeout)
                            }
                            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                            let ready = poll(&descriptor, 1, 200)
                            if ready == 0 { continue }
                            if ready < 0 {
                                if errno == EINTR { continue }
                                return POSIXError(.init(rawValue: errno) ?? .EIO)
                            }
                            let result = read(fd, buffer.baseAddress?.advanced(by: received), count - received)
                            if result < 0 {
                                if errno == EINTR { continue }
                                return POSIXError(.init(rawValue: errno) ?? .EIO)
                            }
                            if result == 0 { break }
                            received += result
                            deadline = ContinuousClock.now + stallTimeout
                        }
                        return nil
                    }
                    if let failure {
                        continuation.resume(throwing: failure)
                    } else {
                        continuation.resume(returning: received == count ? data : Data(data.prefix(received)))
                    }
                }
            }
        } onCancel: {
            isCancelled.withLock { $0 = true }
        }
    }

    /// The last bytes of a stream, for error messages.
    private final class OutputTail: Sendable {
        private let limit: Int
        private let bytes = Mutex(Data())

        init(limit: Int) { self.limit = limit }

        func append(_ more: ArraySlice<UInt8>) {
            bytes.withLock {
                $0.append(contentsOf: more)
                if $0.count > limit { $0 = Data($0.suffix(limit)) }
            }
        }

        var data: Data { bytes.withLock { $0 } }
    }

    /// A long-lived child the caller supervises itself.
    ///
    /// `run` and `runStreaming` both wait for exit, which is the right shape for
    /// every tool the agent shells out to. The per-network resolver is the first
    /// thing the agent owns that is *meant* to keep running (STR-40): libvirt
    /// supervises QEMU and swtpm, Firecracker is driven over its API socket, and
    /// the agent itself assumes an external supervisor — so there was nothing to
    /// reuse.
    public struct SpawnedProcess: Sendable {
        private final class Lifecycle: Sendable {
            let process: Mutex<Process>

            init(process: Process) {
                self.process = Mutex(process)
            }
        }

        private let lifecycle: Lifecycle

        fileprivate init(process: Process) {
            self.lifecycle = Lifecycle(process: process)
        }

        public var processIdentifier: Int32 {
            lifecycle.process.withLock(\.processIdentifier)
        }

        public var isRunning: Bool {
            lifecycle.process.withLock(\.isRunning)
        }

        /// Sends SIGTERM, then SIGKILL after a grace period if it is still
        /// running. The same escalation `run`'s timeout path uses, exposed
        /// because a supervisor stopping a resolver has the identical problem.
        public func terminate(grace: Duration = ProcessRunner.signalEscalationGrace) async {
            let pid = lifecycle.process.withLock { process -> Int32? in
                guard process.isRunning else { return nil }
                return process.processIdentifier
            }
            guard let pid else { return }
            await ProcessRunner.terminateProcess(pid: pid, grace: grace) {
                self.lifecycle.process.withLock(\.isRunning)
            }
        }
    }

    /// Launches a child and returns without waiting for it.
    ///
    /// Output goes to `logPath` (both streams, appended) rather than to pipes.
    /// A pipe nobody drains fills its buffer and blocks the child forever, which
    /// for a resolver means one that answered until it had logged 64KB — the
    /// worst kind of failure, since it looks like a network problem. A file has
    /// no such ceiling, and it is what an operator debugging the host will
    /// reach for anyway.
    ///
    /// `workingDirectory` is set because the rendered Corefile references its
    /// zone files by relative path, which is what keeps the file legible and
    /// relocatable.
    /// `onExit` is invoked with the child's termination status when it dies.
    ///
    /// Installed as `terminationHandler` **before** `run()`, which is the only
    /// safe way to observe exit here: `waitUntilExit()` parks the calling thread
    /// for the child's entire lifetime, so a supervisor watching one long-lived
    /// child per network would consume a cooperative-pool thread per network and
    /// eventually starve every actor in the agent. It can also miss its wakeup
    /// outright (see the type doc). The handler is driven by the same event that
    /// performs the reap, so it cannot miss.
    public static func spawn(
        executableURL: URL,
        arguments: [String],
        workingDirectory: String? = nil,
        logPath: String? = nil,
        environment: [String: String]? = nil,
        onExit: (@Sendable (Int32) -> Void)? = nil
    ) throws -> SpawnedProcess {
        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments
        if let environment { process.environment = environment }
        if let onExit {
            process.terminationHandler = { finished in onExit(finished.terminationStatus) }
        }
        if let workingDirectory {
            process.currentDirectoryURL = URL(fileURLWithPath: workingDirectory)
        }
        if let logPath {
            // Truncated when it has grown past the cap, rather than rotated.
            // A supervised child is respawned often enough that this is checked
            // regularly, and the alternative — an append-only file with no
            // ceiling — is a resolver that fills `/var/lib` on a host whose
            // upstreams are down and whose `errors` plugin is logging every
            // SERVFAIL. Losing the older half of a log nobody has read is the
            // cheaper failure; the recent lines are the ones that explain a
            // crash loop.
            if let size = fileSize(atPath: logPath), size > maximumSpawnLogBytes {
                try? Data().write(to: URL(fileURLWithPath: logPath))
            } else if !FileManager.default.fileExists(atPath: logPath) {
                FileManager.default.createFile(atPath: logPath, contents: nil)
            }
            if let handle = FileHandle(forWritingAtPath: logPath) {
                handle.seekToEndOfFile()
                process.standardOutput = handle
                process.standardError = handle
            }
        }
        try process.run()
        return SpawnedProcess(process: process)
    }

    /// Size past which `spawn` truncates a child's log rather than appending to
    /// it. Big enough to hold a crash loop's worth of context, small enough
    /// that a hundred of them do not matter on a hypervisor.
    static let maximumSpawnLogBytes: Int64 = 16 << 20  // 16 MiB

    /// Whether a process id is alive, for adopting a child this agent started
    /// before it restarted. `kill(pid, 0)` is the portable liveness probe: it
    /// performs the permission check and delivers nothing.
    ///
    /// Liveness alone is deliberately not enough for adoption — pids are
    /// recycled — so callers pair it with a check that the process is the
    /// binary they expect.
    public static func isAlive(pid: Int32) -> Bool {
        pid > 0 && kill(pid, 0) == 0
    }

    /// Sends SIGTERM and escalates to SIGKILL when the process is still alive
    /// after the grace period. Returns as soon as the process has stopped. The
    /// liveness closure prevents signaling a recycled pid when a caller has a
    /// stronger exit latch than `kill(pid, 0)`.
    public static func terminateProcess(
        pid: Int32,
        grace: Duration = signalEscalationGrace,
        isStillRunning: @escaping @Sendable () -> Bool
    ) async {
        guard isStillRunning() else { return }
        kill(pid, SIGTERM)
        // Callers such as the network pass hold up other work until this
        // returns, so it ends when the process does, not after the whole grace.
        let deadline = ContinuousClock.now + grace
        while ContinuousClock.now < deadline {
            do { try await Task.sleep(for: min(.milliseconds(20), deadline - .now)) } catch { break }
            guard isStillRunning() else { return }
        }
        guard isStillRunning() else { return }
        kill(pid, SIGKILL)
    }

    /// Current size of `path` via `stat(2)`, or nil if it cannot be read.
    static func fileSize(atPath path: String) -> Int64? {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        return Int64(info.st_size)
    }

    /// Grace between SIGTERM and SIGKILL for a timed-out child.
    public static let signalEscalationGrace: Duration = .seconds(2)

    /// How long the timed-out path waits for the termination handler before
    /// throwing anyway — bounded because a grandchild can delay the handler
    /// indefinitely on Linux (see the comment at the call site).
    private static let exitObservationGrace: Duration = .seconds(3)

    /// Extra time the drains get beyond the child's own budget, so a child
    /// killed at its deadline still has its final bytes collected before the
    /// readers give up.
    private static let drainGrace: TimeInterval = 3

    /// Reads a file descriptor to EOF on a background queue, or until
    /// `deadline` passes. Nil deadline reads to EOF unconditionally — the
    /// behaviour every caller without a timeout relies on.
    private static func drain(
        fd: Int32,
        deadline: Date? = nil,
        outputBudget: OutputBudget? = nil,
        processID: Int32? = nil,
        processIsRunning: (@Sendable () -> Bool)? = nil,
        deadlineExceeded: TimeoutFlag? = nil
    ) async -> Data {
        await withCheckedContinuation { continuation in
            // A drain can block for the child's entire lifetime. Global queues
            // share workers with Swift's timer wakeups on Linux: enough quiet
            // pipes can postpone the watchdog until an unrelated child exits.
            // A private serial queue lets Dispatch compensate for its blocked
            // worker. Use one per pipe so stderr never waits behind stdout.
            DispatchQueue(label: "strato.process-runner.pipe-drain").async {
                var data = Data()
                let bufferSize = 4096
                var buffer = [UInt8](repeating: 0, count: bufferSize)
                while true {
                    if outputBudget?.isExceeded == true { break }
                    if deadline != nil || outputBudget != nil {
                        // Poll in slices so an expired deadline is noticed even
                        // while a grandchild holds the write end open and no
                        // bytes are arriving.
                        let remaining = deadline?.timeIntervalSinceNow ?? 1
                        if remaining <= 0 {
                            deadlineExceeded?.trip()
                            break
                        }
                        var pollFD = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                        let slice = Int32(min(remaining, outputBudget == nil ? 1 : 0.1) * 1000)
                        let ready = poll(&pollFD, 1, slice)
                        if ready < 0 {
                            if errno == EINTR { continue }
                            break
                        }
                        if ready == 0 { continue }
                    }
                    let count = buffer.withUnsafeMutableBytes { ptr in
                        read(fd, ptr.baseAddress, bufferSize)
                    }
                    if count < 0 {
                        if errno == EINTR { continue }
                        break
                    }
                    if count == 0 { break }
                    if let outputBudget, !outputBudget.accept(count) {
                        if let processID, processIsRunning?() != false { kill(processID, SIGKILL) }
                        break
                    }
                    data.append(contentsOf: buffer.prefix(count))
                }
                continuation.resume(returning: data)
            }
        }
    }

    /// Installs a termination handler on `process` and returns a latch that
    /// opens when it fires. Must be called before `process.run()` — a
    /// fast-exiting child could otherwise terminate before the handler is
    /// installed and never signal it.
    private static func exitSignal(for process: Process) -> ExitLatch {
        let latch = ExitLatch()
        process.terminationHandler = { _ in latch.signal() }
        return latch
    }

    /// Suspends until the process's termination handler has fired. Once this
    /// returns, the process's `terminationStatus` is valid.
    ///
    /// Deliberately NOT cancellation-aware: callers run under cancelling
    /// timeouts (e.g. `StageBudget`), and returning early would let them read
    /// `terminationStatus` while the child is still alive — a trap on Linux.
    private static func waitForExit(_ exited: ExitLatch) async {
        await exited.wait()
    }

    /// A one-shot latch bridging `Process.terminationHandler` to async. Safe
    /// against every ordering: the handler may fire before, during, or after a
    /// wait suspends. The waits use bare continuations with no cancellation
    /// handler, so a cancelled caller still waits for the signal.
    final class ExitLatch: Sendable {
        private struct Waiter {
            let continuation: CheckedContinuation<Bool, Never>
            var timer: Task<Void, Never>?
        }

        private struct State {
            var signaled = false
            var nextID: UInt64 = 0
            var waiters: [UInt64: Waiter] = [:]
        }

        private let state = Mutex(State())

        func signal() {
            let waiters = state.withLock { state in
                state.signaled = true
                defer { state.waiters = [:] }
                return state.waiters
            }
            for waiter in waiters.values {
                waiter.timer?.cancel()
                waiter.continuation.resume(returning: true)
            }
        }

        /// Whether the child has already exited, for the timeout watchdog's
        /// last-moment check before it signals by pid.
        var isSignaled: Bool {
            state.withLock(\.signaled)
        }

        /// Waits for the signal for at most `budget`, and returns whether it
        /// came. Every command with a timeout ends in this wait, usually a
        /// moment before the termination handler fires, so it has to wake on
        /// the signal: polling would add its interval to each command.
        func wait(upTo budget: Duration) async -> Bool {
            guard budget > .zero else { return isSignaled }
            return await withCheckedContinuation { continuation in
                guard let id = register(continuation) else { return }
                // Unstructured, so a cancelled caller keeps its whole budget.
                let timer = Task.detached { [self] in
                    guard (try? await Task.sleep(for: budget)) != nil else { return }
                    let waiter = state.withLock { $0.waiters.removeValue(forKey: id) }
                    waiter?.continuation.resume(returning: false)
                }
                let isWaiting = state.withLock { state in
                    state.waiters[id]?.timer = timer
                    return state.waiters[id] != nil
                }
                if !isWaiting { timer.cancel() }
            }
        }

        func wait() async {
            _ = await withCheckedContinuation { continuation in
                _ = register(continuation)
            }
        }

        /// Adds a waiter, or resumes it at once when the signal already came
        /// and returns nil.
        private func register(_ continuation: CheckedContinuation<Bool, Never>) -> UInt64? {
            let id = state.withLock { state -> UInt64? in
                guard !state.signaled else { return nil }
                state.nextID += 1
                state.waiters[state.nextID] = Waiter(continuation: continuation)
                return state.nextID
            }
            if id == nil { continuation.resume(returning: true) }
            return id
        }
    }

    /// One-way flag recording that the timeout watchdog fired, so `run` can
    /// tell a SIGTERM it requested from one the child received elsewhere.
    private final class TimeoutFlag: Sendable {
        private let tripped = Mutex(false)

        func trip() {
            tripped.withLock { $0 = true }
        }

        var isTripped: Bool {
            tripped.withLock { $0 }
        }
    }

    /// A combined stdout/stderr byte ceiling shared by both drain queues.
    /// Once crossed, both drains stop retaining data and the child is killed.
    private final class OutputBudget: @unchecked Sendable {
        private let lock = NSLock()
        private let limit: Int
        private var consumed = 0
        private var exceeded = false

        init(limit: Int) {
            self.limit = max(1, limit)
        }

        func accept(_ count: Int) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard !exceeded, consumed <= limit - count else {
                exceeded = true
                return false
            }
            consumed += count
            return true
        }

        var isExceeded: Bool {
            lock.lock()
            defer { lock.unlock() }
            return exceeded
        }
    }
}
