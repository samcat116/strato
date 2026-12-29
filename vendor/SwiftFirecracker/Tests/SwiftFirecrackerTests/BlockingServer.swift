import Foundation

#if os(Linux)
import Glibc
#else
import Darwin
#endif

/// Threads and sockets for the fake servers, whose calls block.
enum BlockingServer {
    /// Runs `body` on a thread of its own.
    ///
    /// Never on a dispatch queue: on Linux, Swift concurrency runs on the same
    /// worker threads. A few fake servers waiting in `accept` or `read` would
    /// take them all, and every test in the process would stall until
    /// libdispatch adds threads, seconds later.
    static func run(_ body: @escaping @Sendable () -> Void) {
        Thread.detachNewThread(body)
    }

    /// Closes a listening socket and ends the `accept` that waits on it.
    static func closeListener(_ fd: Int32) {
        // On Linux, `close` alone leaves a waiting `accept` waiting.
        // `Int32(...)` because Glibc imports SHUT_RDWR as `Int`.
        _ = shutdown(fd, Int32(SHUT_RDWR))
        close(fd)
    }
}
