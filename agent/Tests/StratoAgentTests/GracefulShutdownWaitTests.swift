import StratoAgentCore
import Testing

@Suite("Graceful shutdown wait")
struct GracefulShutdownWaitTests {
    private struct Unreadable: Error {}

    @Test("a failed state read does not cut the guest's shutdown short")
    func failedReadKeepsWaiting() async throws {
        var reads = 0
        let poweredOff = try await GracefulShutdownWait.run(budget: .seconds(30), interval: .milliseconds(1)) {
            reads += 1
            if reads < 3 { throw Unreadable() }
            return reads == 5
        }
        #expect(poweredOff)
        #expect(reads == 5)
    }

    @Test("a guest that never powers off uses up its budget")
    func stubbornGuestRunsOutOfBudget() async throws {
        let elapsed = try await ContinuousClock().measure {
            let poweredOff = try await GracefulShutdownWait.run(
                budget: .milliseconds(50), interval: .milliseconds(5)
            ) { throw Unreadable() }
            #expect(!poweredOff)
        }
        #expect(elapsed >= .milliseconds(50))
    }

    @Test("a cancelled wait is not an answer")
    func cancellationThrows() async {
        let wait = Task {
            try await GracefulShutdownWait.run(budget: .seconds(30), interval: .milliseconds(5)) { false }
        }
        wait.cancel()
        await #expect(throws: CancellationError.self) { try await wait.value }
    }
}
