import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import StratoShared
import WebSocketKit

/// Why a connection to a sandbox port failed.
public struct SandboxPortError: Error, Equatable, Sendable {
    public let reason: SandboxPortFailure
    public let message: String
}

/// One connection to a TCP port inside a sandbox, carried by a WebSocket.
struct SandboxPortConnection: Sendable {
    /// Its two directions end separately, like those of the TCP connection.
    let bytes: FlowControlledStream
    private let websocket: WebSocket

    private enum Received: Sendable {
        case binary(Data)
        case text(String)
    }

    /// Returns once something in the sandbox has accepted the connection.
    static func open(
        url: URL, authorization: RequestAuthorization, on group: any EventLoopGroup
    ) async throws -> SandboxPortConnection {
        // Filled on the event loop and emptied by one task, which keeps the
        // frames in order. The window bounds what can wait in between.
        let (frames, queue) = AsyncStream.makeStream(of: Received.self)
        let websocket = try await connect(url: url, authorization: authorization, on: group) { websocket in
            websocket.onBinary { _, buffer in queue.yield(.binary(Data(buffer.readableBytesView))) }
            websocket.onText { _, text in queue.yield(.text(text)) }
            websocket.onClose.whenComplete { _ in queue.finish() }
        }

        let bytes = FlowControlledStream(window: SandboxStreamLimits.window) { frame in
            switch frame {
            case .data(let data, let end):
                if !data.isEmpty { try await websocket.send([UInt8](data)) }
                if end { try await websocket.send(SandboxPortFrame.end.text) }
            case .window(let count):
                try await websocket.send(SandboxPortFrame.window(count).text)
            }
        }
        let connection = SandboxPortConnection(bytes: bytes, websocket: websocket)
        let (connected, didConnect) = AsyncThrowingStream.makeStream(of: Void.self)
        Task {
            let lost = SandboxPortError(reason: .failed, message: "The connection to the control plane was lost")
            do {
                for await frame in frames {
                    switch frame {
                    case .binary(let data): try await bytes.receive(data)
                    case .text(let text):
                        switch try SandboxPortFrame(text: text) {
                        case .connected: didConnect.finish()
                        case .window(let count): try await bytes.receiveCredit(count)
                        case .end: try await bytes.receive(Data(), end: true)
                        case .error(let reason, let message):
                            throw SandboxPortError(reason: reason, message: message)
                        }
                    }
                }
                throw lost
            } catch {
                didConnect.finish(throwing: error)
                await bytes.close(error: error)
            }
        }
        do {
            // If this fails, the reason is in what the control plane said.
            try? await websocket.send(SandboxPortFrame.window(SandboxStreamLimits.window).text)
            for try await _ in connected {}
            try Task.checkCancellation()
        } catch {
            await connection.close()
            throw error
        }
        return connection
    }

    func close() async {
        await bytes.close(error: CancellationError())
        if !websocket.isClosed { websocket.close(code: .normalClosure, promise: nil) }
    }

    private static func connect(
        url: URL, authorization: RequestAuthorization, isRepeat: Bool = false, on group: any EventLoopGroup,
        prepare: @escaping @Sendable (WebSocket) -> Void
    ) async throws -> WebSocket {
        let headers = HTTPHeaders(
            try authorization.headers(method: "GET", url: url).map { ($0.name, $0.value) })
        do {
            return try await withCheckedThrowingContinuation { continuation in
                WebSocket.connect(
                    to: url, headers: headers,
                    configuration: .init(maxFrameSize: 1 << 20), on: group
                ) { websocket in
                    // Here, on the event loop, no frame can have been missed.
                    prepare(websocket)
                    continuation.resume(returning: websocket)
                }.whenFailure { continuation.resume(throwing: $0) }
            }
        } catch WebSocketClient.Error.invalidResponseStatus(let head) {
            if !isRepeat,
                authorization.proofWasRefused(
                    status: Int(head.status.code), header: { head.headers.first(name: $0) })
            {
                return try await connect(
                    url: url, authorization: authorization, isRepeat: true, on: group, prepare: prepare)
            }
            throw CLIError.api(status: Int(head.status.code), message: refusal(head.status))
        } catch {
            throw CLIError.network("Could not connect to the control plane: \(error)")
        }
    }

    private static func refusal(_ status: HTTPResponseStatus) -> String {
        switch status {
        case .unauthorized: "The control plane did not accept the credentials"
        case .forbidden: "You do not have permission to connect to this sandbox's ports (needs sandbox:exec)"
        case .notFound: "The sandbox does not exist, or the control plane is too old to forward ports"
        default: "The control plane refused the connection"
        }
    }
}
