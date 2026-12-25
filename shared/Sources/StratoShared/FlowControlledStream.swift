import Foundation

/// One end of a two-way byte stream carried in messages, with flow control.
///
/// Neither end sends more than the other has said it will take, so a reader
/// that stops reading stops the writer at the far end, and neither end holds
/// more than one window of unread bytes. The owner passes frames from the peer
/// to ``receive(_:end:)`` and ``receiveCredit(_:)``, in order; this type hands
/// frames for the peer to the `send` closure it was created with.
///
/// One task may read and one may write at a time.
public actor FlowControlledStream {
    public enum Frame: Equatable, Sendable {
        /// The next bytes. After `end`, this side sends no more of them.
        case data(Data, end: Bool)
        /// The peer may send this many more bytes.
        case window(Int)
    }

    public enum Failure: Error, Equatable, Sendable {
        /// The peer sent more than it was allowed, or an impossible credit.
        case peerBrokeFlowControl
        /// The stream is closed, or this side had already ended its direction.
        case closed
    }

    private enum End {
        case open
        case closed((any Error)?)
    }

    private let window: Int
    private let maxDataBytes: Int
    private let send: @Sendable (Frame) async throws -> Void

    // From the peer.
    private var unread: [Data] = []
    private var unreadBytes = 0
    /// Bytes read here that the peer has not been given credit for.
    private var uncredited = 0
    private var peerEnded = false
    private var reader: CheckedContinuation<Void, Never>?

    // Towards the peer.
    private var credit: Int
    private var writeEnded = false
    private var writer: CheckedContinuation<Void, Never>?

    private var end = End.open

    /// - Parameters:
    ///   - window: Unread bytes this end allows the peer, which the peer has
    ///     been or will be told outside this type.
    ///   - credit: Bytes the peer has already said it will take.
    public init(
        window: Int, credit: Int = 0, maxDataBytes: Int = SandboxStreamLimits.maxDataBytes,
        send: @escaping @Sendable (Frame) async throws -> Void
    ) {
        self.window = window
        self.credit = credit
        self.maxDataBytes = maxDataBytes
        self.send = send
    }

    // MARK: From the peer

    public func receive(_ data: Data, end: Bool = false) throws {
        guard case .open = self.end else { return }
        guard !peerEnded, unreadBytes + uncredited + data.count <= window else {
            throw Failure.peerBrokeFlowControl
        }
        if !data.isEmpty {
            unreadBytes += data.count
            // Many tiny messages would otherwise cost far more than their bytes.
            if let last = unread.last, last.count + data.count <= maxDataBytes {
                unread[unread.count - 1].append(data)
            } else {
                unread.append(data)
            }
        }
        peerEnded = end
        wakeReader()
    }

    public func receiveCredit(_ bytes: Int) throws {
        guard bytes >= 0, credit <= Int(UInt32.max) - bytes else { throw Failure.peerBrokeFlowControl }
        credit += bytes
        wakeWriter()
    }

    /// The stream is over. What already arrived can still be read; after it,
    /// ``read()`` ends normally, or throws `error` if there is one. Only the
    /// first call counts.
    public func close(error: (any Error)? = nil) {
        guard case .open = end else { return }
        end = .closed(error)
        wakeReader()
        wakeWriter()
    }

    // MARK: Reading and writing

    /// The next bytes from the peer, or `nil` when there will be no more.
    ///
    /// Reading again is what tells the peer that the previous bytes have been
    /// dealt with, so finish with them first.
    public func read() async throws -> Data? {
        while true {
            try Task.checkCancellation()
            if case .open = end, !peerEnded, uncredited * 2 >= window {
                let bytes = uncredited
                uncredited = 0
                try await send(.window(bytes))
                continue
            }
            if !unread.isEmpty {
                let data = unread.removeFirst()
                unreadBytes -= data.count
                uncredited += data.count
                return data
            }
            if peerEnded { return nil }
            if case .closed(let error) = end {
                if let error { throw error }
                return nil
            }
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    precondition(reader == nil, "a stream has one reader at a time")
                    reader = continuation
                }
            } onCancel: {
                Task { await self.wakeReader() }
            }
        }
    }

    /// Sends `data` in as many messages as it takes, waiting whenever the peer
    /// has not made room for it.
    public func write(_ data: Data) async throws {
        var rest = data[...]
        while !rest.isEmpty {
            try Task.checkCancellation()
            try checkWritable()
            guard credit > 0 else {
                await withTaskCancellationHandler {
                    await withCheckedContinuation { continuation in
                        precondition(writer == nil, "a stream has one writer at a time")
                        writer = continuation
                    }
                } onCancel: {
                    Task { await self.wakeWriter() }
                }
                continue
            }
            let part = rest.prefix(min(credit, maxDataBytes))
            credit -= part.count
            rest = rest.dropFirst(part.count)
            try await send(.data(Data(part), end: false))
        }
    }

    /// Tells the peer that nothing more will be written. Reading goes on.
    public func endWriting() async throws {
        try checkWritable()
        writeEnded = true
        try await send(.data(Data(), end: true))
    }

    private func checkWritable() throws {
        if case .closed(let error) = end { throw error ?? Failure.closed }
        if writeEnded { throw Failure.closed }
    }

    private func wakeReader() {
        reader?.resume()
        reader = nil
    }

    private func wakeWriter() {
        writer?.resume()
        writer = nil
    }
}
