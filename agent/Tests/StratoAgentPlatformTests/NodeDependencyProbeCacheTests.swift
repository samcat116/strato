import Foundation
import StratoAgentCore
import Synchronization
import Testing

@Suite("Dependency probe cache")
struct NodeDependencyProbeCacheTests {
    @Test("one failed probe is asked again on the next pass, and a result is kept")
    func failedProbeIsNotCached() async {
        let cache = NodeDependencyProbeCache<String>()
        let start = Date(timeIntervalSince1970: 1_000)
        let answers = Mutex<[String?]>([nil, "3.5.0", nil, "3.6.0"])
        let probe: @Sendable () async -> String? = { answers.withLock { $0.removeFirst() } }

        #expect(await cache.value(maxAge: 300, now: start, load: probe) == nil)
        #expect(await cache.value(maxAge: 300, now: start.addingTimeInterval(15), load: probe) == "3.5.0")
        #expect(await cache.value(maxAge: 300, now: start.addingTimeInterval(30), load: probe) == "3.5.0")
        #expect(await cache.value(maxAge: 300, now: start.addingTimeInterval(400), load: probe) == "3.5.0")
        #expect(await cache.value(maxAge: 300, now: start.addingTimeInterval(401), load: probe) == "3.6.0")
    }
}
