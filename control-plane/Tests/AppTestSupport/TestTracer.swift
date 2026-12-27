import Foundation
import InMemoryTracing
import Tracing

/// Keeps every span in memory and, unlike the tracer it wraps, reads and writes
/// the W3C `traceparent` that travels between the control plane and an agent.
///
/// A process can install one tracer, once, so all tests of a target share this
/// one. Look only at the spans of a trace or name that the test made up.
package struct TestTracer: Tracer {
    /// Installs the tracer on first use.
    package static let shared: TestTracer = {
        let tracer = TestTracer()
        InstrumentationSystem.bootstrap(tracer)
        return tracer
    }()

    private let spans = InMemoryTracer(
        idGenerator: .init(
            nextTraceID: { UUID().uuidString.replacing("-", with: "").lowercased() },
            nextSpanID: { String(UUID().uuidString.replacing("-", with: "").lowercased().prefix(16)) }),
        recordInjections: false, recordExtractions: false)

    /// The finished spans of one trace, in the order they ended.
    package func spans(inTrace traceID: String) -> [FinishedInMemorySpan] {
        spans.finishedSpans.filter { $0.spanContext.traceID == traceID }
    }

    package func spans(named name: String) -> [FinishedInMemorySpan] {
        spans.finishedSpans.filter { $0.operationName == name }
    }

    package func startSpan<Instant: TracerInstant>(
        _ operationName: String, context: @autoclosure () -> ServiceContext, ofKind kind: SpanKind,
        at instant: @autoclosure () -> Instant, function: String, file fileID: String, line: UInt
    ) -> InMemorySpan {
        spans.startSpan(
            operationName, context: context(), ofKind: kind, at: instant(), function: function, file: fileID,
            line: line)
    }

    package func forceFlush() {}

    package func inject<Carrier, Inject: Injector>(
        _ context: ServiceContext, into carrier: inout Carrier, using injector: Inject
    ) where Inject.Carrier == Carrier {
        guard let span = context.inMemorySpanContext else { return }
        injector.inject("00-\(span.traceID)-\(span.spanID)-01", forKey: "traceparent", into: &carrier)
    }

    package func extract<Carrier, Extract: Extractor>(
        _ carrier: Carrier, into context: inout ServiceContext, using extractor: Extract
    ) where Extract.Carrier == Carrier {
        let parts = extractor.extract(key: "traceparent", from: carrier)?.split(separator: "-") ?? []
        guard parts.count == 4 else { return }
        context.inMemorySpanContext = InMemorySpanContext(
            traceID: String(parts[1]), spanID: String(parts[2]), parentSpanID: nil)
    }
}
