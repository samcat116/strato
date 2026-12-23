import Foundation
import Logging

/// The attempt, delay and logging bookkeeping image transfers share.
///
/// What counts as transient stays with each caller, because their contracts
/// differ: `OCIRegistryClient` reads it from returned statuses and classified
/// errors, `ImageCacheService` from what its injected fetcher reports. An
/// attempt answers `.retry` with the error to surface if no later attempt
/// succeeds; anything it throws is terminal and propagates unchanged.
///
/// **Cancellation** ends the transfer with `CancellationError`, both during a
/// delay and straight after a failed attempt. Transports commonly report a
/// cancelled request as an ordinary network error, so without the second check
/// a caller whose deadline expired would be told of a transfer failure that
/// never happened, or would start another attempt nobody is waiting for.
struct TransferRetry: Sendable {
    enum Outcome<Value> {
        case success(Value)
        case retry(any Error)
    }

    static let defaultMaxAttempts = 3
    static let defaultBaseDelay = Duration.seconds(2)

    var maxAttempts = Self.defaultMaxAttempts
    /// The delay before the second attempt. It doubles for each one after.
    var baseDelay = Self.defaultBaseDelay
    /// Injectable so tests can assert the schedule without sleeping it out.
    var sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }

    func run<Value>(
        _ message: Logger.Message, url: URL, logger: Logger,
        isolation: isolated (any Actor)? = #isolation,
        attempt perform: () async throws -> Outcome<Value>
    ) async throws -> Value {
        var attempt = 1
        var delay = baseDelay
        while true {
            switch try await perform() {
            case .success(let value):
                return value
            case .retry(let error):
                try Task.checkCancellation()
                guard attempt < maxAttempts else { throw error }
                attempt += 1
                logger.warning(
                    message,
                    metadata: [
                        "url": .string(url.absoluteString),
                        "attempt": .stringConvertible(attempt),
                        "error": .string(String(describing: error)),
                    ])
                try await sleep(delay)
                delay *= 2
            }
        }
    }
}
