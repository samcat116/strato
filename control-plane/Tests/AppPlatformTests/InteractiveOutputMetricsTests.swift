import Foundation
import Logging
import MetricsTestKit
import NIOConcurrencyHelpers
import Testing

@testable import App

@Suite("Interactive output metrics")
struct InteractiveOutputMetricsTests {
    /// Holds every write until released, like a browser that stopped reading.
    final class HeldSink: BrowserFrameSink, @unchecked Sendable {
        private let lock = NIOLock()
        private var pending: [@Sendable (Result<Void, any Error>) -> Void] = []

        func send(_ frame: BrowserFrame, completion: @escaping @Sendable (Result<Void, any Error>) -> Void) {
            lock.withLock { pending.append(completion) }
        }

        func releaseAll() {
            let held = lock.withLock { () -> [@Sendable (Result<Void, any Error>) -> Void] in
                defer { pending.removeAll() }
                return pending
            }
            for completion in held { completion(.success(())) }
        }
    }

    @Test("The queued-bytes gauge follows a backlog as it builds and drains")
    func queuedBytesGaugeTracksBacklog() throws {
        let metrics = TestMetrics()
        let admission = InteractiveSessionAdmission(
            limits: .init(sessionBytes: 1024, sessionFrames: 16, replicaBytes: 4096, replicaSessions: 4),
            logger: Logger(label: "interactive-output-metrics-test"),
            metricsFactory: metrics)
        let lease = try #require(admission.admit(.serialConsole))
        defer { lease.release() }
        let sink = HeldSink()
        let output = BoundedBrowserOutput(sink: sink, admission: admission) { _ in }

        // Admission alone publishes zero; the backlog is visible while the
        // session set is unchanged.
        let gauge = try metrics.expectGauge("strato_interactive_output_queued_bytes")
        #expect(gauge.lastValue == 0)
        #expect(output.send(.binary(Array(repeating: 0x41, count: 100))))
        #expect(gauge.lastValue == 100)
        #expect(output.send(.text("hello")))
        #expect(gauge.lastValue == 105)

        // Once the writes complete the gauge returns to zero, not a stale value.
        sink.releaseAll()
        #expect(gauge.lastValue == 0)
        #expect(admission.snapshot.queuedBytes == 0)
    }
}
