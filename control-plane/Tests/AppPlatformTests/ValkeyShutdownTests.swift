import AppTestSupport
import Foundation
import NIOConcurrencyHelpers
import Testing
import Valkey
import Vapor

@testable import App

@Suite("Valkey shutdown on a disposable Valkey", .enabled(if: Environment.get("STRATO_RATELIMIT_VALKEY_PORT") != nil))
struct ValkeyShutdownTests {
    /// Shutdown cancels the client's run loop and its subscriptions together, so
    /// either can end first. Up to valkey-swift 1.6.0, a subscription ending last
    /// trapped the process (#2055), and which one wins varies from run to run.
    @Test("Cancelling the client and its live subscriptions together never traps")
    func cancelWithLiveSubscriptions() async throws {
        let port = try #require(Environment.get("STRATO_RATELIMIT_VALKEY_PORT").flatMap(Int.init))
        for _ in 0..<200 {
            let app = try await Application.make(.testing)
            let endpoint = ValkeyConfiguration(hostname: "127.0.0.1", port: port)
            app.configureValkey(.init(coordination: endpoint, session: endpoint, warnings: []))
            let client = app.coordinationValkey
            app.valkeyTasks.spawn { await client.run() }

            let store = ValkeyCoordinationStore(app: app)
            let channels = (0..<3).map { "fixture:shutdown:\($0):\(UUID())" }
            let heard = NIOLockedValueBox<Set<String>>([])
            do {
                for channel in channels {
                    try await store.subscribe(channel: channel) { _ in
                        heard.withLockedValue { _ = $0.insert(channel) }
                    }
                }
                // Hearing a message is the proof that a subscription is live.
                let deadline = ContinuousClock.now + .seconds(10)
                while heard.withLockedValue({ $0.count }) < channels.count {
                    try #require(ContinuousClock.now < deadline, "Subscriptions never became live")
                    for channel in channels { try await store.publish(channel: channel, message: "ping") }
                    try await Task.sleep(for: .milliseconds(2))
                }
            } catch {
                app.valkeyTasks.cancelAll()
                try await app.shutdownForTesting()
                throw error
            }
            app.valkeyTasks.cancelAll()
            try await app.shutdownForTesting()
        }
    }
}
