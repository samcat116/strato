#if os(Linux)
import Foundation
import StratoAgentCore
import SwiftFirecracker

/// A byte stream on a guest vsock connection whose opening exchange is done.
actor VsockGuestStream: GuestByteStream {
    private let connection: VsockConnection
    private var decoder = GuestStreamChunk.Decoder()

    init(_ connection: VsockConnection) {
        self.connection = connection
    }

    func read() async throws -> Data? {
        while !decoder.ended {
            guard let input = try await connection.nextBytes() else {
                throw GuestControlError.malformedResponse("the sandbox closed the stream before its end")
            }
            let bytes = try decoder.decode(input)
            if !bytes.isEmpty { return bytes }
        }
        return nil
    }

    func write(_ data: Data) async throws {
        try await connection.write(GuestStreamChunk.encode(data))
    }

    func endWriting() async throws {
        try await connection.write(GuestStreamChunk.end)
    }

    func close() async {
        await connection.close()
    }
}
#endif
