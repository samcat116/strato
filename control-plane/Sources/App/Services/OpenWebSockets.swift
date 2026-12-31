import NIOConcurrencyHelpers
import NIOCore
import Vapor

/// The sockets to agents and browsers that are open on this replica, so that
/// they can be closed before it stops.
///
/// Vapor leaves open sockets alone. Left to itself, it waits ten seconds for them,
/// gives up, and clears the application, and then the next frame or close on one of
/// them ends the process with a fatal error.
final class OpenWebSockets: Sendable {
    private struct State {
        var sockets: [ObjectIdentifier: WebSocket] = [:]
        var isClosing = false
    }

    private let state = NIOLockedValueBox(State())

    var count: Int { state.withLockedValue { $0.sockets.count } }

    /// Call this first after an upgrade, on the socket's event loop. If it
    /// returns false, the replica is stopping and the socket is closed already.
    func add(_ socket: WebSocket) -> Bool {
        let id = ObjectIdentifier(socket)
        let isAdded = state.withLockedValue { state in
            if !state.isClosing { state.sockets[id] = socket }
            return !state.isClosing
        }
        guard isAdded else {
            Self.close(socket)
            return false
        }
        socket.onClose.whenComplete { [weak self, eventLoop = socket.eventLoop] _ in
            // One tick later, when everybody else who waits for the close has
            // started what they do about it.
            eventLoop.execute { _ = self?.state.withLockedValue { $0.sockets.removeValue(forKey: id) } }
        }
        return true
    }

    /// Closes every socket, and every new one. Returns when they are closed, or
    /// after `limit`.
    func closeAll(limit: Duration = .seconds(3)) async {
        let sockets = state.withLockedValue { state in
            state.isClosing = true
            return Array(state.sockets.values)
        }
        for socket in sockets {
            socket.eventLoop.execute { Self.close(socket) }
        }
        let deadline = ContinuousClock.now + limit
        while !state.withLockedValue({ $0.sockets.isEmpty }), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    private static func close(_ socket: WebSocket) {
        // Agents and browsers connect again, to a replica that stays.
        _ = socket.close(code: .goingAway)
        // Ends the connection of a peer that doesn't answer the close.
        socket.pingInterval = .seconds(1)
    }
}

extension Application {
    private struct OpenWebSocketsKey: StorageKey, LockKey { typealias Value = OpenWebSockets }

    var openWebSockets: OpenWebSockets { lazyService(OpenWebSocketsKey.self) { OpenWebSockets() } }
}

/// The HTTP requests that this replica is working on.
///
/// The server only knows its connections. When the client hangs up, the
/// connection is gone but its request runs on, and still uses the database.
final class RunningRequests: Sendable {
    private let state = NIOLockedValueBox(0)

    var count: Int { state.withLockedValue { $0 } }

    fileprivate func change(by difference: Int) { state.withLockedValue { $0 += difference } }

    /// Returns when no request runs, or at `deadline`.
    func waitForAll(until deadline: ContinuousClock.Instant) async {
        while count > 0, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }
}

/// Counts every request, so it has to be the outermost middleware.
struct RunningRequestsMiddleware: Middleware {
    let requests: RunningRequests

    func respond(to request: Request, chainingTo next: any Responder) -> EventLoopFuture<Response> {
        requests.change(by: 1)
        return next.respond(to: request).always { _ in requests.change(by: -1) }
    }
}

extension Application {
    private struct RunningRequestsKey: StorageKey, LockKey { typealias Value = RunningRequests }

    var runningRequests: RunningRequests { lazyService(RunningRequestsKey.self) { RunningRequests() } }
}

/// Ends all connections and requests before anything that serves them stops: no
/// new ones, sockets closed, waiting polls answered, and other requests given
/// `limit` to finish.
///
/// Vapor itself stops the server last, after Fluent has closed the databases, and
/// a request that reads `req.db` in between ends the process (#2294).
///
/// Runs before `BackgroundTaskLifecycle`, which then waits for what the closed
/// sockets leave to do in the database.
struct ConnectionsLifecycle: LifecycleHandler {
    /// With the time that `BackgroundTaskRegistry.drain` takes at most, well
    /// inside the 60 seconds that the Compose and Helm deployments allow.
    var limit: Duration = .seconds(20)

    func shutdownAsync(_ application: Application) async {
        let deadline = ContinuousClock.now + limit
        await application.desiredStatePollRegistry.stop()
        // Waits for the connections, for up to its own `shutdownTimeout`.
        async let serverStops: Void = application.server.shutdown()
        await application.openWebSockets.closeAll()
        await serverStops
        // Last, when no connection is left that could bring another one.
        await application.runningRequests.waitForAll(until: deadline)

        let left = application.runningRequests.count
        if left > 0 {
            application.logger.error(
                "Requests are still running, and the database closes now",
                metadata: ["requests": .stringConvertible(left)])
        }
    }
}
