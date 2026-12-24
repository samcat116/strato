import Foundation
import Logging
import Synchronization
import Testing

@testable import StratoAgentCore

@Suite("Image transfer retry")
struct TransferRetryTests {
    private struct Failure: Error, Equatable {
        let attempt: Int
    }

    private let url = URL(string: "https://registry.example.com/blob")!
    private let logger = Logger(label: "test")

    @Test("three attempts by default, 2 and 4 seconds apart, ending in the last error")
    func defaultSchedule() async {
        let delays = Mutex<[Duration]>([])
        var retry = TransferRetry()
        retry.sleep = { delay in delays.withLock { $0.append(delay) } }

        var attempts = 0
        await #expect(throws: Failure(attempt: 3)) {
            let _: Int = try await retry.run("retrying", url: url, logger: logger) {
                attempts += 1
                return .retry(Failure(attempt: attempts))
            }
        }
        #expect(attempts == 3)
        #expect(delays.withLock { $0 } == [.seconds(2), .seconds(4)])
    }

    @Test("both callers keep the default schedule")
    func callersUseDefaults() {
        let registry = OCIRegistryClient.Configuration()
        #expect(registry.maxAttempts == 3)
        #expect(registry.retryBaseDelay == .seconds(2))
    }

    @Test("cancellation during a delay ends the transfer without another attempt")
    func cancelledWhileWaiting() async {
        let (sleeping, startedSleeping) = AsyncStream.makeStream(of: Void.self)
        var retry = TransferRetry()
        retry.sleep = { _ in
            startedSleeping.yield()
            try await Task.sleep(for: .seconds(3600))
        }

        let attempts = Mutex(0)
        let transfer = Task { [retry, url, logger] in
            let _: Int = try await retry.run("retrying", url: url, logger: logger) {
                attempts.withLock { $0 += 1 }
                return .retry(Failure(attempt: 1))
            }
        }
        for await _ in sleeping { break }
        transfer.cancel()

        await #expect(throws: CancellationError.self) { try await transfer.value }
        #expect(attempts.withLock { $0 } == 1)
    }

    @Test("an attempt that failed because of cancellation is reported as cancellation", arguments: [1, 3])
    func cancelledDuringAttempt(maxAttempts: Int) async {
        let retry = TransferRetry(maxAttempts: maxAttempts, baseDelay: .zero)
        let transfer = Task { [url, logger] in
            let _: Int = try await retry.run("retrying", url: url, logger: logger) {
                withUnsafeCurrentTask { $0?.cancel() }
                return .retry(URLError(.cancelled))
            }
        }
        await #expect(throws: CancellationError.self) { try await transfer.value }
    }
}
