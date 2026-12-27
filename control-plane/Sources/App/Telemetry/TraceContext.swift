import Fluent
import Foundation
import ServiceContextModule
import Tracing

/// The trace of the request that asked for a change, in the form it is stored
/// beside the change and sent to the agent that carries it out (STR-463): the
/// W3C Trace Context `traceparent`.
///
/// The work may start on another replica, after the request has been answered,
/// so it cannot inherit the request's context the way a function call does.
enum TraceContext {
    private static let key = "traceparent"

    /// Of the current span. Nil without one, and while tracing is off.
    static var current: String? {
        guard let context = ServiceContext.current else { return nil }
        var carrier: [String: String] = [:]
        InstrumentationSystem.instrument.inject(context, into: &carrier, using: DictionaryCarrier())
        return carrier[key]
    }

    /// The context below which new spans join the trace. Nil without a trace.
    static func context(of traceparent: String?) -> ServiceContext? {
        guard let traceparent else { return nil }
        var context = ServiceContext.topLevel
        InstrumentationSystem.instrument.extract([key: traceparent], into: &context, using: DictionaryCarrier())
        return context
    }

    private struct DictionaryCarrier: Injector, Extractor {
        func inject(_ value: String, forKey key: String, into carrier: inout [String: String]) {
            carrier[key] = value
        }

        func extract(key: String, from carrier: [String: String]) -> String? { carrier[key] }
    }
}

/// Runs one round of work that no request asked for below a span of its own.
/// Without it, every database query and Valkey command of the round would be a
/// trace by itself, because their libraries find no span to add theirs to.
func withBackgroundSpan<T>(
    _ name: String,
    isolation: isolated (any Actor)? = #isolation,
    _ operation: () async throws -> T
) async rethrows -> T {
    // Top level on purpose: a loop inherits the context of whatever started it,
    // which may be a request that ended long ago.
    try await withSpan(name, context: .topLevel, ofKind: .internal) { _ in
        try await operation()
    }
}

extension Database {
    /// FluentKit's `transaction`, keeping the current trace.
    ///
    /// FluentKit runs the closure in a task that it starts from an event loop,
    /// where there is no task-local context to inherit. Every query inside a
    /// transaction would start a trace of its own, and whatever is recorded there
    /// would not know which request it belongs to.
    ///
    /// A declaration in this module hides an imported one of the same type, so
    /// this method is used at every call site. The type is only the same with
    /// both `@concurrent`: this module enables `NonisolatedNonsendingByDefault`
    /// and FluentKit does not. Without them a call is ambiguous.
    ///
    /// Hiding only works inside this module. The tests import it with
    /// `@testable` and see both; `@_disfavoredOverload` gives them FluentKit's.
    @_disfavoredOverload
    @concurrent
    func transaction<T: Sendable>(
        _ closure: @escaping @Sendable @concurrent (any Database) async throws -> T
    ) async throws -> T {
        let context = ServiceContext.current
        return try await transaction { database in
            self.eventLoop.makeFutureWithTask {
                try await ServiceContext.$current.withValue(context) {
                    try await closure(database)
                }
            }
        }.get()
    }
}

extension DefaultTracerClock.Timestamp {
    init(_ date: Date) {
        self.init(nanosecondsSinceEpoch: UInt64(max(0, date.timeIntervalSince1970) * 1_000_000_000))
    }
}
