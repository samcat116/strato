import Testing

@testable import StratoAgentCore

@Suite("Control-plane reconnect backoff")
struct ControlPlaneReconnectBackoffTests {
    @Test("The base delay doubles from 1 second and stays at 30")
    func baseDelaySequence() {
        var backoff = ControlPlaneReconnectBackoff()
        var bases: [Double] = []
        for _ in 0..<8 {
            bases.append(backoff.baseSeconds)
            backoff.recordFailure()
        }
        #expect(bases == [1, 2, 4, 8, 16, 30, 30, 30])
    }

    @Test("Jitter adds up to 30 percent, so the longest delay is 39 seconds")
    func jitterRange() {
        var backoff = ControlPlaneReconnectBackoff()
        for base in [1.0, 2, 4, 8, 16, 30, 30] {
            let shortest = backoff.delay(jitter: 0)
            let longest = backoff.delay(jitter: 1)
            #expect(shortest == .seconds(base))
            #expect(abs(longest / .seconds(base) - 1.3) < 0.000_001)

            for _ in 0..<100 {
                #expect((shortest...longest).contains(backoff.delay()))
            }
            backoff.recordFailure()
        }
        #expect(backoff.delay(jitter: 1) == .seconds(39))
    }

    @Test("Asking for a delay does not lengthen the next one")
    func delayDoesNotAdvance() {
        let backoff = ControlPlaneReconnectBackoff()
        _ = backoff.delay()
        _ = backoff.delay()
        #expect(backoff.baseSeconds == 1)
    }
}

@Suite("Control-plane reconnect state")
struct ControlPlaneReconnectStateTests {
    @Test("A second socket loss invalidates recovery already in progress")
    func secondLossInvalidatesCurrentAttempt() {
        var state = ControlPlaneReconnectState()

        #expect(state.recordConnectionLoss() == .startLoop)
        let firstAttempt = state.beginAttempt()

        #expect(state.recordConnectionLoss() == .loopAlreadyActive)
        #expect(!state.canFinish(firstAttempt))

        let retry = state.beginAttempt()
        #expect(state.canFinish(retry))

        state.finishLoop()
        #expect(state.recordConnectionLoss() == .startLoop)
    }

    @Test("A socket loss during startup remains pending until startup hands it off")
    func startupLossIsRemembered() {
        var state = ControlPlaneReconnectState()

        state.recordStartupConnectionLoss()
        #expect(state.connectionWasLostDuringStartup)
        let consumedLoss = state.consumeStartupConnectionLoss()
        #expect(consumedLoss)
        #expect(!state.connectionWasLostDuringStartup)
        let consumedAgain = state.consumeStartupConnectionLoss()
        #expect(!consumedAgain)
    }

    @Test("A queued frame cannot cross a connection generation")
    func interactiveFenceRejectsQueuedFrameFromLostSocket() {
        var websocketState = ControlPlaneWebSocketState()
        let first = websocketState.beginConnection()
        let connectedFirst = websocketState.markConnected(first)
        #expect(connectedFirst)

        var fence = ControlPlaneInteractiveSessionFence()
        fence.activate(generation: first)
        #expect(fence.accepts(generation: first))

        fence.quiesce()
        #expect(!fence.accepts(generation: first))

        let successor = websocketState.beginConnection()
        let connectedSuccessor = websocketState.markConnected(successor)
        #expect(connectedSuccessor)
        fence.activate(generation: successor)
        #expect(fence.accepts(generation: successor))
        #expect(!fence.accepts(generation: first))
    }
}
