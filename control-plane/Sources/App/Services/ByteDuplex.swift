import Foundation

/// A two-way stream of bytes whose directions end separately, like TCP's.
protocol ByteDuplex: Sendable {
    /// The next bytes, or `nil` once the other end has sent everything. Throws
    /// when the stream was cut off before that.
    func read() async throws -> Data?
    /// Returns when the bytes have been accepted, so a slow reader at the far
    /// end slows the writer down.
    func write(_ data: Data) async throws
    /// Nothing more will be written. Reading goes on.
    func endWriting() async throws
}

extension ByteDuplex {
    /// Copies everything both ways until both directions have ended, or throws
    /// as soon as either stream fails. Closes neither stream.
    func relay(with other: some ByteDuplex) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await self.copyAll(to: other) }
            group.addTask { try await other.copyAll(to: self) }
            // Unlike `waitForAll`, this stops at the first failure.
            while try await group.next() != nil {}
        }
    }

    private func copyAll(to other: some ByteDuplex) async throws {
        while let data = try await read() {
            try await other.write(data)
        }
        try await other.endWriting()
    }
}

extension SandboxStream: ByteDuplex {}
