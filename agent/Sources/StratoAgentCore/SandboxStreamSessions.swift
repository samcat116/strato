import Foundation
import Logging
import StratoShared

/// Opens byte streams to something inside a running sandbox.
public protocol SandboxStreamOpener: Sendable {
    /// Throws a ``SandboxStreamError`` when the guest turns the stream down.
    /// The stream ends when the sandbox stops, and counts as use of the sandbox
    /// until ``closeStream(sessionId:)``.
    func openStream(
        sandboxId: String, sessionId: String, target: SandboxStreamTarget
    ) async throws -> any GuestByteStream

    /// Close a stream and forget it. Idempotent.
    func closeStream(sessionId: String) async
}

/// The agent's end of the byte streams the control plane has open into
/// sandboxes (STR-318): joins each one to a ``GuestByteStream`` until both
/// directions have ended or either side gives up.
public actor SandboxStreamSessions {
    /// Streams open at once on this agent.
    public static let maxSessions = 1024

    private struct Session {
        let flow: FlowControlledStream
        let runtime: any SandboxStreamOpener
    }

    private var sessions: [String: Session] = [:]
    private let send: @Sendable (any WebSocketMessage) async throws -> Void
    private let logger: Logger

    /// - Parameter send: Delivers a message to the control plane. Messages of
    ///   one stream are handed over one at a time, in order.
    public init(logger: Logger, send: @escaping @Sendable (any WebSocketMessage) async throws -> Void) {
        self.logger = logger
        self.send = send
    }

    public var openCount: Int { sessions.count }

    public func open(_ message: SandboxStreamOpenMessage, runtime: any SandboxStreamOpener) async {
        let sessionID = message.sessionID
        // Ids are minted per stream, so a repeat is a replayed message.
        guard sessions[sessionID] == nil else { return }
        guard sessions.count < Self.maxSessions else {
            await sendClose(sessionID, .refused, "This host already has \(Self.maxSessions) streams open")
            return
        }
        let flow = FlowControlledStream(window: SandboxStreamLimits.window, credit: Int(message.window)) {
            [send] frame in
            switch frame {
            case .data(let data, let end):
                try await send(SandboxStreamDataMessage(sessionID: sessionID, data: data, end: end))
            case .window(let bytes):
                try await send(SandboxStreamWindowMessage(sessionID: sessionID, bytes: bytes))
            }
        }
        sessions[sessionID] = Session(flow: flow, runtime: runtime)
        Task { await run(message, flow: flow, runtime: runtime) }
    }

    public func receive(_ message: SandboxStreamDataMessage) async {
        await update(message.sessionID) { try await $0.receive(message.data, end: message.end) }
    }

    public func receive(_ message: SandboxStreamWindowMessage) async {
        await update(message.sessionID) { try await $0.receiveCredit(Int(message.bytes)) }
    }

    /// The control plane gave the stream up and expects no answer.
    public func close(_ message: SandboxStreamCloseMessage) async {
        await abandon(message.sessionID)
    }

    /// The control plane is out of reach, so nobody is left to read the streams.
    public func closeAll() async {
        for sessionID in Array(sessions.keys) { await abandon(sessionID) }
    }

    private func update(_ sessionID: String, _ body: (FlowControlledStream) async throws -> Void) async {
        guard let session = sessions[sessionID] else { return }
        do {
            try await body(session.flow)
        } catch {
            await fail(sessionID, error)
        }
    }

    private func abandon(_ sessionID: String) async {
        guard let session = sessions.removeValue(forKey: sessionID) else { return }
        await session.flow.close(error: SandboxStreamError(.cancelled))
        await session.runtime.closeStream(sessionId: sessionID)
    }

    private func fail(_ sessionID: String, _ error: any Error) async {
        guard sessions[sessionID] != nil else { return }
        await abandon(sessionID)
        let failure = Self.failure(error)
        logger.debug(
            "Sandbox stream failed",
            metadata: ["strato.session.id": .string(sessionID), "error": .string(failure.localizedDescription)])
        await sendClose(sessionID, failure.reason, failure.localizedDescription)
    }

    private func run(
        _ message: SandboxStreamOpenMessage, flow: FlowControlledStream, runtime: any SandboxStreamOpener
    ) async {
        let sessionID = message.sessionID
        do {
            let guest = try await runtime.openStream(
                sandboxId: message.sandboxID, sessionId: sessionID, target: message.target)
            // Given up while the guest was still answering.
            guard sessions[sessionID] != nil else {
                await runtime.closeStream(sessionId: sessionID)
                return
            }
            try await send(SandboxStreamOpenedMessage(sessionID: sessionID, window: SandboxStreamLimits.window))
            try await Self.join(guest, flow)
        } catch {
            await fail(sessionID, error)
            return
        }
        guard sessions.removeValue(forKey: sessionID) != nil else { return }
        await runtime.closeStream(sessionId: sessionID)
        await sendClose(sessionID, .finished, nil)
    }

    /// Copies both ways until both directions have ended. An error in either
    /// one ends both.
    private static func join(_ guest: any GuestByteStream, _ flow: FlowControlledStream) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                while let data = try await guest.read() { try await flow.write(data) }
                try await flow.endWriting()
            }
            group.addTask {
                while let data = try await flow.read() { try await guest.write(data) }
                try await guest.endWriting()
            }
            do {
                while try await group.next() != nil {}
            } catch {
                // A read from the guest only ends with its connection.
                await guest.close()
                throw error
            }
        }
    }

    private func sendClose(_ sessionID: String, _ reason: SandboxStreamCloseReason, _ detail: String?) async {
        do {
            try await send(SandboxStreamCloseMessage(sessionID: sessionID, reason: reason, detail: detail))
        } catch {
            // Without a connection the control plane ends the stream itself.
            logger.debug("Could not report the end of a sandbox stream: \(error.localizedDescription)")
        }
    }

    private static func failure(_ error: any Error) -> SandboxStreamError {
        if let error = error as? SandboxStreamError { return error }
        if let error = error as? SandboxRuntimeError {
            return switch error {
            case .runtimeUnavailable, .sandboxNotFound, .checkpointInProgress:
                SandboxStreamError(.unavailable, error.localizedDescription)
            default: SandboxStreamError(.failed, error.localizedDescription)
            }
        }
        if error is SandboxSuspensionGuard.GateError {
            return SandboxStreamError(.unavailable, error.localizedDescription)
        }
        return SandboxStreamError(.failed, error.localizedDescription)
    }
}
