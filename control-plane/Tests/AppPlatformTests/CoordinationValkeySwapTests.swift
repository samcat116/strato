import AppTestSupport
import Foundation
import Testing
import Valkey
import Vapor

@testable import App

@Suite("Coordination on a disposable Valkey", .enabled(if: Environment.get("STRATO_RATELIMIT_VALKEY_PORT") != nil))
struct CoordinationValkeySwapTests {
    @Test("A swap returns the value it replaced and starts the expiry over")
    func swap() async throws {
        let port = try #require(Environment.get("STRATO_RATELIMIT_VALKEY_PORT").flatMap(Int.init))
        let app = try await Application.make(.testing)
        let endpoint = ValkeyConfiguration(hostname: "127.0.0.1", port: port)
        app.configureValkey(.init(coordination: endpoint, session: endpoint, warnings: []))
        let client = app.coordinationValkey
        let run = Task { await client.run() }
        let key = "fixture:swap:\(UUID())"
        do {
            let store = ValkeyCoordinationStore(app: app)
            #expect(try await store.swapValue(key, value: "a", ttlSeconds: 100) == nil)
            #expect(try await store.swapValue(key, value: "b", ttlSeconds: 1) == "a")
            #expect(try await store.swapValue(key, value: "b", ttlSeconds: 1) == "b")
            try await Task.sleep(for: .milliseconds(1_100))
            #expect(try await store.swapValue(key, value: "c", ttlSeconds: 1) == nil)
        } catch {
            run.cancel()
            try await app.shutdownForTesting()
            throw error
        }
        run.cancel()
        try await app.shutdownForTesting()
    }
}
