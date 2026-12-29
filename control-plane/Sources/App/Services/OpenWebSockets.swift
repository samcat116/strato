import NIOConcurrencyHelpers
import NIOCore
import Vapor

/// The sockets to agents and browsers that are open on this replica, so that
/// they can be closed before it stops.
///
/// Vapor leaves open sockets alone. It waits ten seconds for them, gives up, and
/// clears the application, and then the next frame or close on one of them ends
/// the process with a fatal error.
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

/// Runs before `BackgroundTaskLifecycle`, which then waits for what the closed
/// sockets leave to do in the database.
struct OpenWebSocketsLifecycle: LifecycleHandler {
    func shutdownAsync(_ application: Application) async {
        await application.openWebSockets.closeAll()
    }
}
