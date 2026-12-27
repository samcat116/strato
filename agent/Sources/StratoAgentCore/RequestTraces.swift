import ServiceContextModule
import StratoShared
import Tracing

/// The traces of the requests behind what a sync has this host converge
/// (STR-463), so that the work joins the trace of the request that asked for it.
///
/// The control plane lists a workload only until this host has converged it.
/// Work it does not list, such as correcting drift a week later, starts a trace
/// of its own instead of growing one that is long over.
struct RequestTraces {
    private struct Key: Hashable {
        let kind: WorkloadKind
        let id: String
        let generation: Int64
    }

    private let traceparents: [Key: String]

    init(_ message: DesiredStateMessage) {
        let entries = message.requestTraces.values.map { trace in
            (Key(kind: trace.kind, id: trace.workloadID, generation: trace.generation), trace.traceparent)
        }
        traceparents = Dictionary(entries, uniquingKeysWith: { _, latest in latest })
    }

    /// Where the span for work on `item` belongs. Never nil, so that the work
    /// does not end up in whichever span happened to enqueue it.
    func context(for item: ReconcileWorkItem) -> ServiceContext {
        var context = ServiceContext.topLevel
        if let traceparent = traceparents[Key(kind: item.kind, id: item.id, generation: item.generation)] {
            InstrumentationSystem.instrument.extract(
                ["traceparent": traceparent], into: &context, using: DictionaryExtractor())
        }
        return context
    }

    private struct DictionaryExtractor: Extractor {
        func extract(key: String, from carrier: [String: String]) -> String? { carrier[key] }
    }
}
