import Foundation
import NIOCore
import NIOPosix
import StratoShared

/// Which local port leads to which port in the sandbox.
public struct PortMapping: Equatable, Sendable {
    /// 0 picks a free one.
    public let local: Int
    public let remote: Int

    /// Reads `PORT` or `LOCAL:PORT`.
    public init(_ argument: String) throws {
        let parts = argument.split(separator: ":", omittingEmptySubsequences: false).map { UInt16($0) }
        guard (1...2).contains(parts.count), let remote = parts[parts.count - 1], remote > 0, let local = parts[0]
        else {
            throw CLIError.config("'\(argument)' is not a port. Use PORT or LOCAL:PORT, such as 3000 or 8080:3000.")
        }
        self.local = Int(local)
        self.remote = Int(remote)
    }
}

/// Listens on local ports and carries every connection it accepts to a port
/// inside a sandbox, through the control plane.
public struct SandboxPortForwarder: Sendable {
    public enum Event: Equatable, Sendable {
        case listening(address: String, remotePort: Int)
        /// Nothing in the sandbox answers on this port yet.
        case nothingListening(remotePort: Int)
        case connectionFailed(remotePort: Int, message: String)
    }

    private let connect: @Sendable (_ remotePort: Int) async throws -> SandboxPortConnection
    private let group = MultiThreadedEventLoopGroup.singleton

    public init(serverURL: URL, sandboxID: String, credentials: CredentialSession) {
        self.init(serverURL: serverURL, sandboxID: sandboxID) { try await credentials.authorization() }
    }

    init(
        serverURL: URL, sandboxID: String,
        authorization: @escaping @Sendable () async throws -> RequestAuthorization
    ) {
        connect = { [group] port in
            let id = sandboxID.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(["-"])) ?? ""
            return try await SandboxPortConnection.open(
                url: websocketURL(serverURL: serverURL, path: "/api/sandboxes/\(id)/ports/\(port)/connect"),
                authorization: authorization(), on: group)
        }
    }

    /// Runs until it is cancelled. Throws at the start if the sandbox can't be
    /// reached or a local port can't be used; afterwards, a failure ends only
    /// the connection that it happened on.
    public func run(
        _ mappings: [PortMapping], address: String = "127.0.0.1",
        onEvent: @escaping @Sendable (Event) -> Void
    ) async throws {
        for port in Set(mappings.map(\.remote)).sorted() {
            do {
                try await connect(port).close()
            } catch let error as SandboxPortError where error.reason == .refused {
                onEvent(.nothingListening(remotePort: port))
            } catch let error as SandboxPortError {
                throw CLIError.guestExec(error.message)
            }
        }
        try await withThrowingTaskGroup(of: Void.self) { tasks in
            for mapping in mappings {
                let listener = try await listen(address: address, mapping: mapping)
                let bound = listener.channel.localAddress
                let host = address.contains(":") ? "[\(address)]" : address
                onEvent(
                    .listening(address: "\(host):\(bound?.port ?? mapping.local)", remotePort: mapping.remote))
                tasks.addTask { try await accept(from: listener, remotePort: mapping.remote, onEvent: onEvent) }
            }
            while try await tasks.next() != nil {}
        }
    }

    private typealias LocalChannel = NIOAsyncChannel<ByteBuffer, ByteBuffer>

    private func listen(address: String, mapping: PortMapping) async throws -> NIOAsyncChannel<LocalChannel, Never> {
        do {
            return try await ServerBootstrap(group: group)
                .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
                .childChannelOption(.allowRemoteHalfClosure, value: true)
                .bind(host: address, port: mapping.local) { channel in
                    channel.eventLoop.makeCompletedFuture {
                        try LocalChannel(
                            wrappingChannelSynchronously: channel,
                            configuration: .init(isOutboundHalfClosureEnabled: true))
                    }
                }
        } catch let error as IOError {
            let hint =
                switch error.errnoCode {
                case EADDRINUSE: "it is in use. Choose another one"
                case EACCES: "only root may use it. Choose another one"
                default: "\(error). Try another one"
                }
            let example = mapping.remote < 1024 ? 8000 + mapping.remote : mapping.remote + 1
            throw CLIError.config(
                "Can't listen on local port \(mapping.local): \(hint), such as \(example):\(mapping.remote).")
        }
    }

    private func accept(
        from listener: NIOAsyncChannel<LocalChannel, Never>, remotePort: Int,
        onEvent: @escaping @Sendable (Event) -> Void
    ) async throws {
        try await listener.executeThenClose { clients in
            try await withThrowingDiscardingTaskGroup { tasks in
                for try await client in clients {
                    tasks.addTask {
                        do {
                            try await forward(client, to: remotePort)
                        } catch let error as SandboxPortError {
                            onEvent(.connectionFailed(remotePort: remotePort, message: error.message))
                        } catch let error as CLIError {
                            onEvent(.connectionFailed(remotePort: remotePort, message: error.description))
                        } catch {
                            // The local program went away, or this is stopping.
                        }
                    }
                }
            }
        }
    }

    private func forward(_ client: LocalChannel, to remotePort: Int) async throws {
        try await client.executeThenClose { inbound, outbound in
            let remote = try await connect(remotePort)
            do {
                try await withThrowingTaskGroup(of: Void.self) { group in
                    group.addTask {
                        for try await buffer in inbound {
                            try await remote.bytes.write(Data(buffer.readableBytesView))
                        }
                        try Task.checkCancellation()
                        try await remote.bytes.endWriting()
                    }
                    group.addTask {
                        while let data = try await remote.bytes.read() {
                            try await outbound.write(ByteBuffer(bytes: data))
                        }
                        outbound.finish()
                    }
                    while try await group.next() != nil {}
                }
            } catch {
                await remote.close()
                throw error
            }
            await remote.close()
        }
    }
}
