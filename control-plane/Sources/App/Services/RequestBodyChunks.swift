import NIOConcurrencyHelpers
import NIOCore
import Vapor

extension Request {
    /// The streamed body, read as fast as the loop that consumes it.
    ///
    /// Use this instead of iterating over `body`. Vapor's own iterator ends the
    /// whole process when its reader is cancelled while it asks for more (#2091,
    /// Vapor 4.122).
    var bodyChunks: RequestBodyChunks { RequestBodyChunks(request: self) }
}

/// The body can be read once. An iteration that is cancelled ends like one that
/// is complete, so check for cancellation before relying on the end.
struct RequestBodyChunks: AsyncSequence, Sendable {
    typealias Element = ByteBuffer

    typealias Producer = NIOThrowingAsyncSequenceProducer<
        ByteBuffer, any Error, NIOAsyncSequenceProducerBackPressureStrategies.HighLowWatermark, RequestBodyDemand
    >

    let request: Request

    func makeAsyncIterator() -> Producer.AsyncIterator {
        let demand = RequestBodyDemand()
        let producer = Producer.makeSequence(
            elementType: ByteBuffer.self, failureType: (any Error).self,
            backPressureStrategy: .init(lowWatermark: 5, highWatermark: 20),
            finishOnDeinit: true, delegate: demand)
        let source = producer.source
        let eventLoop = request.eventLoop

        request.body.drain { part in
            switch part {
            case .buffer(let chunk):
                switch source.yield(chunk) {
                case .produceMore: return eventLoop.makeSucceededVoidFuture()
                case .stopProducing: return demand.next(on: eventLoop)
                case .dropped: return eventLoop.makeFailedFuture(CancellationError())
                }
            case .error(let error): source.finish(error)
            case .end: source.finish()
            }
            return eventLoop.makeSucceededVoidFuture()
        }
        return producer.sequence.makeAsyncIterator()
    }
}

/// When the client may send more of a body. The reader's calls come from any
/// thread and in any order, also after the reader has gone.
final class RequestBodyDemand: NIOAsyncSequenceProducerDelegate, Sendable {
    private enum State {
        case idle
        /// The reader asked before the client was told to wait.
        case wanted
        case waiting(EventLoopPromise<Void>)
        case ended
    }

    private let state = NIOLockedValueBox(State.idle)

    /// Succeeds when the reader wants more, and fails when it has gone.
    func next(on eventLoop: any EventLoop) -> EventLoopFuture<Void> {
        state.withLockedValue { state in
            switch state {
            case .idle:
                let promise = eventLoop.makePromise(of: Void.self)
                state = .waiting(promise)
                return promise.futureResult
            case .waiting(let promise): return promise.futureResult
            case .wanted:
                state = .idle
                return eventLoop.makeSucceededVoidFuture()
            case .ended: return eventLoop.makeFailedFuture(CancellationError())
            }
        }
    }

    func produceMore() {
        let waiting = state.withLockedValue { state -> EventLoopPromise<Void>? in
            switch state {
            case .idle, .wanted: state = .wanted
            case .waiting(let promise):
                state = .idle
                return promise
            case .ended: break
            }
            return nil
        }
        waiting?.succeed()
    }

    func didTerminate() {
        let waiting = state.withLockedValue { state -> EventLoopPromise<Void>? in
            defer { state = .ended }
            if case .waiting(let promise) = state { return promise }
            return nil
        }
        waiting?.fail(CancellationError())
    }
}
