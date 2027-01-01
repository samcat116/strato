import Dispatch
import Foundation
import Synchronization

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

public func parseGuestExecEnvironment(_ values: [String]) throws -> [String: String]? {
    guard !values.isEmpty else { return nil }
    var result: [String: String] = [:]
    for value in values {
        guard let separator = value.firstIndex(of: "=") else {
            throw CLIError.config("Invalid --env '\(value)'; expected KEY=VALUE.")
        }
        let key = String(value[..<separator])
        guard !key.isEmpty else {
            throw CLIError.config("Invalid --env '\(value)'; the key cannot be empty.")
        }
        result[key] = String(value[value.index(after: separator)...])
    }
    return result
}

/// Converts a POSIX file descriptor into a cancellation-friendly async byte
/// stream that ends at end of file. Neither implementation parks a thread in a
/// blocking `read(2)` that would outlive the remote process.
public func fileHandleDataStream(_ handle: FileHandle) -> AsyncStream<Data> {
    #if canImport(Darwin)
    // The dispatch source under `readabilityHandler` never fires at the end of
    // a regular file, so input redirected from one would never end.
    if isRegularFile(handle) { return pollingDataStream(handle) }
    return AsyncStream { continuation in
        handle.readabilityHandler = { readable in
            let data = readable.availableData
            if data.isEmpty {
                readable.readabilityHandler = nil
                continuation.finish()
            } else {
                continuation.yield(data)
            }
        }
        continuation.onTermination = { _ in
            handle.readabilityHandler = nil
        }
    }
    #else
    // `readabilityHandler` and the dispatch source under it can't be used on
    // Linux: they never report end of file for a pipe whose writer has already
    // closed it, and never fire at all for /dev/null. The remote command would
    // then wait for its input to end forever.
    return pollingDataStream(handle)
    #endif
}

#if canImport(Darwin)
private func isRegularFile(_ handle: FileHandle) -> Bool {
    var status = stat()
    return fstat(handle.fileDescriptor, &status) == 0 && status.st_mode & S_IFMT == S_IFREG
}
#endif

private func pollingDataStream(_ handle: FileHandle) -> AsyncStream<Data> {
    AsyncStream { continuation in
        let stop = PollingReaderStop()
        continuation.onTermination = { _ in stop.request() }
        Thread.detachNewThread {
            readUntilEnd(of: handle, stop: stop) { continuation.yield($0) }
            continuation.finish()
        }
    }
}

private final class PollingReaderStop: Sendable {
    private let requested = Mutex(false)

    var isRequested: Bool { requested.withLock { $0 } }

    func request() { requested.withLock { $0 = true } }
}

/// Returns at end of file, on a read error, or shortly after `stop` is
/// requested. Waiting in `poll(2)` with a timeout is what lets it notice `stop`.
private func readUntilEnd(of handle: FileHandle, stop: PollingReaderStop, onData: (Data) -> Void) {
    let stopCheckMilliseconds: Int32 = 200
    var buffer = [UInt8](repeating: 0, count: 64 * 1024)
    while !stop.isRequested {
        var descriptor = pollfd(fd: handle.fileDescriptor, events: Int16(POLLIN), revents: 0)
        let ready = poll(&descriptor, 1, stopCheckMilliseconds)
        if ready == 0 || (ready < 0 && errno == EINTR) { continue }
        guard ready > 0, !stop.isRequested else { return }

        // Hang-ups and errors are also "ready"; `read` tells them apart from data.
        let count = read(descriptor.fd, &buffer, buffer.count)
        if count > 0 {
            onData(Data(buffer[..<count]))
        } else if count == 0 || (errno != EINTR && errno != EAGAIN) {
            return
        }
    }
}

public func standardOutputIsTerminal() -> Bool {
    isatty(STDOUT_FILENO) == 1
}

public func standardInputIsTerminal() -> Bool {
    isatty(STDIN_FILENO) == 1
}

public protocol GuestExecTerminal: AnyObject, Sendable {
    func enterRawMode() throws
    func restore()
    func size() throws -> GuestExecTerminalSize
}

/// Scopes raw mode to one async operation. The defer is the single restoration
/// path for normal return, thrown errors, and task cancellation.
public func withRawTerminal<Result: Sendable>(
    _ terminal: any GuestExecTerminal,
    operation: () async throws -> Result
) async throws -> Result {
    try terminal.enterRawMode()
    defer { terminal.restore() }
    return try await operation()
}

/// Owns a local terminal's raw-mode transition. Restoration is idempotent and
/// is also performed during deinitialization as a last-resort safety net.
public final class RawTerminal: GuestExecTerminal, @unchecked Sendable {
    private struct State {
        var original: termios?
    }

    public let inputFileDescriptor: Int32
    public let outputFileDescriptor: Int32
    private let state = Mutex(State())

    public init(
        inputFileDescriptor: Int32 = STDIN_FILENO,
        outputFileDescriptor: Int32 = STDOUT_FILENO
    ) throws {
        guard isatty(inputFileDescriptor) == 1, isatty(outputFileDescriptor) == 1 else {
            throw CLIError.config(
                "Sandbox attach requires terminal stdin and stdout; use 'sandbox exec' for redirected I/O.")
        }
        self.inputFileDescriptor = inputFileDescriptor
        self.outputFileDescriptor = outputFileDescriptor
    }

    deinit {
        restore()
    }

    public func enterRawMode() throws {
        var current = termios()
        guard tcgetattr(inputFileDescriptor, &current) == 0 else {
            throw CLIError.config("Could not read the local terminal settings.")
        }
        var raw = current
        cfmakeraw(&raw)
        guard tcsetattr(inputFileDescriptor, TCSAFLUSH, &raw) == 0 else {
            throw CLIError.config("Could not put the local terminal into raw mode.")
        }
        state.withLock { state in
            state.original = current
        }
    }

    public func restore() {
        let saved = state.withLock { state -> termios? in
            defer { state.original = nil }
            return state.original
        }
        if var original = saved {
            _ = tcsetattr(inputFileDescriptor, TCSAFLUSH, &original)
        }
    }

    public func size() throws -> GuestExecTerminalSize {
        var value = winsize()
        guard ioctl(outputFileDescriptor, UInt(TIOCGWINSZ), &value) == 0 else {
            throw CLIError.config("Could not read the local terminal size.")
        }
        let rows = Int(value.ws_row)
        let cols = Int(value.ws_col)
        guard rows > 0, cols > 0 else {
            throw CLIError.config("The local terminal reported an invalid size.")
        }
        return GuestExecTerminalSize(rows: rows, cols: cols)
    }
}

public final class TerminalResizeMonitor: @unchecked Sendable {
    public let sizes: AsyncStream<GuestExecTerminalSize>
    private let source: DispatchSourceSignal

    public init(terminal: RawTerminal) {
        signal(SIGWINCH, SIG_IGN)
        let (sizes, continuation) = AsyncStream.makeStream(of: GuestExecTerminalSize.self)
        self.sizes = sizes
        source = DispatchSource.makeSignalSource(signal: SIGWINCH, queue: .global())
        source.setEventHandler {
            if let size = try? terminal.size() {
                continuation.yield(size)
            }
        }
        source.setCancelHandler {
            continuation.finish()
        }
        source.resume()
    }

    deinit {
        source.cancel()
        signal(SIGWINCH, SIG_DFL)
    }
}

/// Converts process-termination signals into an async event. The command races
/// this stream against the remote session, cancels and closes the WebSocket,
/// and leaves raw mode before re-raising the signal.
public final class TerminalTerminationMonitor: @unchecked Sendable {
    public let signals: AsyncStream<Int32>
    private let continuation: AsyncStream<Int32>.Continuation
    private let sources: [DispatchSourceSignal]
    private let signalNumbers: [Int32]

    public init(signalNumbers: [Int32] = [SIGINT, SIGTERM, SIGHUP]) {
        self.signalNumbers = signalNumbers
        let (signals, continuation) = AsyncStream.makeStream(of: Int32.self)
        self.signals = signals
        self.continuation = continuation
        let delivered = Mutex(false)
        sources = signalNumbers.map { signalNumber in
            signal(signalNumber, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: signalNumber, queue: .global())
            source.setEventHandler {
                let isFirst = delivered.withLock { delivered -> Bool in
                    guard !delivered else { return false }
                    delivered = true
                    return true
                }
                if isFirst {
                    continuation.yield(signalNumber)
                    continuation.finish()
                }
            }
            source.resume()
            return source
        }
    }

    deinit {
        continuation.finish()
        for (source, signalNumber) in zip(sources, signalNumbers) {
            source.cancel()
            signal(signalNumber, SIG_DFL)
        }
    }
}

/// Reinstates the signal's default disposition after session cleanup and then
/// terminates with the same signal visible to the parent process.
public func reraiseTerminationSignal(_ signalNumber: Int32) -> Never {
    signal(signalNumber, SIG_DFL)
    raise(signalNumber)
    _exit(128 + signalNumber)
}
