import Foundation
import Logging
import NIOCore
import NIOPosix
import Synchronization
import Testing

@testable import StratoAgentSPIFFE
import StratoAgentSPIFFETestSupport

/// Direct agent-to-agent connections (STR-13): both ends prove the exact
/// identity the other was told to expect, and a relay never leaves one side
/// open after the other has gone.
@Suite("SPIFFE peer link", .timeLimit(.minutes(1)))
struct SPIFFEPeerLinkTests {
    private static let logger = Logger(label: "test.peer-link")
    private static let group = MultiThreadedEventLoopGroup.singleton
    private static let agentID = "spiffe://strato.local/agent/test-agent"
    private static let rogueID = "spiffe://strato.local/agent/rogue"

    /// Runs a listener as `rogueSVID`, which is simply "the other agent" here.
    @discardableResult
    private func withListener<T: Sendable>(
        _ pki: PinningTestPKI, expecting peers: Set<String>, handshakeTimeout: Duration = .seconds(15),
        handler: @escaping @Sendable (SPIFFEPeerStream) async -> Void,
        _ body: @Sendable (PeerEndpoint) async throws -> T
    ) async throws -> T {
        let svid = pki.rogueSVID
        let listener = SPIFFEPeerListener(
            endpoint: PeerEndpoint(host: "127.0.0.1", port: 0), on: Self.group, logger: Self.logger,
            handshakeTimeout: handshakeTimeout, identity: { svid }, expectedPeers: { peers })
        let (ports, port) = AsyncStream.makeStream(of: Int.self)
        let task = Task { try await listener.run(onBound: { port.yield($0) }, handler: handler) }
        var iterator = ports.makeAsyncIterator()
        let bound = try #require(await iterator.next())
        let result: Result<T, any Error>
        do { result = .success(try await body(PeerEndpoint(host: "127.0.0.1", port: bound))) } catch {
            result = .failure(error)
        }
        task.cancel()
        _ = try? await task.value
        return try result.get()
    }

    @Test("Endpoints parse with IPv4, names and bracketed IPv6, and nothing looser")
    func endpointParsing() throws {
        #expect(try PeerEndpoint(parsing: "10.0.0.7:7443") == PeerEndpoint(host: "10.0.0.7", port: 7443))
        #expect(try PeerEndpoint(parsing: "[fd00::7]:7443") == PeerEndpoint(host: "fd00::7", port: 7443))
        #expect(try PeerEndpoint(parsing: "[fd00::7]:7443").description == "[fd00::7]:7443")
        for text in ["", "host", "host:", ":7443", "fd00::7:7443", "[fd00::7]", "host:0", "host:70000", "host:x"] {
            #expect(throws: SPIFFEPeerLinkError.invalidEndpoint(text)) { try PeerEndpoint(parsing: text) }
        }
    }

    @Test("Two agents that expect each other exchange messages of any size")
    func exchangesMessages() async throws {
        let pki = try PinningTestPKI()
        let large = Data(repeating: 0x5A, count: 3_000_000)
        let echoed = try await withListener(
            pki, expecting: [Self.agentID],
            handler: { stream in
                while let message = try? await stream.receive() {
                    let peer = (try? await stream.peerSPIFFEID()) ?? "none"
                    try? await stream.send(Data(peer.utf8))
                    try? await stream.send(message)
                }
            }
        ) { endpoint in
            try await SPIFFEPeerLink.dial(
                endpoint, expectedPeer: Self.rogueID, svid: pki.agentSVID, on: Self.group, logger: Self.logger
            ) { stream in
                var replies: [Data] = []
                for message in [Data(), Data("hello".utf8), large] {
                    try await stream.send(message)
                    replies.append(try await stream.receive())
                    replies.append(try await stream.receive())
                }
                return replies
            }
        }
        let peer = Data(Self.agentID.utf8)
        #expect(echoed == [peer, Data(), peer, Data("hello".utf8), peer, large])
    }

    #if os(Linux)
    /// The hang this prevents needs a peer that loses power, so this only
    /// checks that the kernel was told, on both ends.
    @Test("Neither end waits minutes for a peer that has gone silent")
    func limitsSilence() async throws {
        let pki = try PinningTestPKI()
        @Sendable func limit(of stream: SPIFFEPeerStream) async throws -> Int {
            Int(
                try await stream.channel.getOption(
                    ChannelOptions.socket(
                        SocketOptionLevel(IPPROTO_TCP), SocketOptionName(TCP_USER_TIMEOUT))
                ).get())
        }
        let limits = try await withListener(
            pki, expecting: [Self.agentID],
            handler: { stream in
                _ = try? await stream.receive()
                let limit = (try? await limit(of: stream)) ?? -1
                try? await stream.send(Data(String(limit).utf8))
            }
        ) { endpoint in
            try await SPIFFEPeerLink.dial(
                endpoint, expectedPeer: Self.rogueID, svid: pki.agentSVID, on: Self.group, logger: Self.logger
            ) { stream in
                try await stream.send(Data())
                return [
                    String(try await limit(of: stream)), String(decoding: try await stream.receive(), as: UTF8.self),
                ]
            }
        }
        #expect(limits == ["15000", "15000"])
    }
    #endif

    @Test("A listener refuses a trust-domain member it was not told to expect", arguments: [[], ["other"]])
    func refusesUnexpectedClient(others: [String]) async throws {
        let pki = try PinningTestPKI()
        let served = Mutex(0)
        try await withListener(
            pki, expecting: Set(others.map { "spiffe://strato.local/agent/\($0)" }),
            handler: { stream in if (try? await stream.receive()) != nil { served.withLock { $0 += 1 } } }
        ) { endpoint in
            await #expect(throws: (any Error).self) {
                try await SPIFFEPeerLink.dial(
                    endpoint, expectedPeer: Self.rogueID, svid: pki.agentSVID, on: Self.group, logger: Self.logger
                ) { stream in
                    try await stream.send(Data("hello".utf8))
                    _ = try await stream.receive()
                }
            }
        }
        #expect(served.withLock { $0 } == 0)
    }

    @Test("A listener refuses the right name signed by the wrong authority")
    func refusesForeignClient() async throws {
        let pki = try PinningTestPKI()
        let foreign = pki.foreignControlPlaneSVID
        try await withListener(
            pki, expecting: [foreign.spiffeID.uri],
            handler: { stream in _ = try? await stream.receive() }
        ) { endpoint in
            await #expect(throws: (any Error).self) {
                try await SPIFFEPeerLink.dial(
                    endpoint, expectedPeer: Self.rogueID, svid: foreign, on: Self.group, logger: Self.logger
                ) { stream in
                    try await stream.send(Data("hello".utf8))
                    _ = try await stream.receive()
                }
            }
        }
    }

    @Test("A dialer refuses an endpoint that is not the agent it was told to call")
    func refusesUnexpectedServer() async throws {
        let pki = try PinningTestPKI()
        try await withListener(pki, expecting: [Self.agentID], handler: { _ in }) { endpoint in
            await #expect(throws: (any Error).self) {
                try await SPIFFEPeerLink.dial(
                    endpoint, expectedPeer: "spiffe://strato.local/agent/someone-else", svid: pki.agentSVID,
                    on: Self.group, logger: Self.logger
                ) { stream in
                    try await stream.send(Data("hello".utf8))
                    _ = try await stream.receive()
                }
            }
        }
    }

    @Test("An oversized length is refused instead of buffered")
    func refusesOversizedMessage() async throws {
        let pki = try PinningTestPKI()
        try await withListener(
            pki, expecting: [Self.agentID],
            handler: { stream in
                _ = try? await stream.receive()
                try? await stream.sendRaw(ByteBuffer(integer: UInt32.max))
                _ = try? await stream.receive()
            }
        ) { endpoint in
            await #expect(throws: SPIFFEPeerLinkError.messageTooLarge(Int(UInt32.max))) {
                try await SPIFFEPeerLink.dial(
                    endpoint, expectedPeer: Self.rogueID, svid: pki.agentSVID, on: Self.group, logger: Self.logger
                ) { stream in
                    try await stream.send(Data("hello".utf8))
                    _ = try await stream.receive()
                }
            }
        }
    }

    @Test("A client that never authenticates is hung up on, and one that has may take its time")
    func handshakeDeadline() async throws {
        let pki = try PinningTestPKI()
        try await withListener(
            pki, expecting: [Self.agentID], handshakeTimeout: .milliseconds(300),
            handler: { stream in
                if let message = try? await stream.receive() { try? await stream.send(message) }
            }
        ) { endpoint in
            let silent = try await ClientBootstrap(group: Self.group)
                .connect(host: endpoint.host, port: endpoint.port).get()
            let clock = ContinuousClock()
            let waited = try await clock.measure { try await silent.closeFuture.get() }
            #expect(waited < .seconds(10))

            let answer = try await SPIFFEPeerLink.dial(
                endpoint, expectedPeer: Self.rogueID, svid: pki.agentSVID, on: Self.group, logger: Self.logger
            ) { stream in
                try await Task.sleep(for: .milliseconds(600))
                try await stream.send(Data("late".utf8))
                return try await stream.receive()
            }
            #expect(answer == Data("late".utf8))
        }
    }

    @Test("Connections that arrive as a listener closes are closed with it, and do not take the agent down")
    func connectionsRacingTheClose() async throws {
        let pki = try PinningTestPKI()
        for _ in 0..<20 {
            let clients = try await withListener(pki, expecting: [Self.agentID], handler: { _ in }) { endpoint in
                let (dialing, started) = AsyncStream.makeStream(of: Void.self)
                let clients = (0..<8).map { _ in
                    Task {
                        started.yield()
                        let channel = try? await ClientBootstrap(group: Self.group)
                            .connect(host: endpoint.host, port: endpoint.port).get()
                        // The kernel can forget a connection it had not handed over
                        // yet. Only a client that speaks, as every dialer does,
                        // is told.
                        try? await channel?.writeAndFlush(ByteBuffer(string: "hello")).get()
                        try? await channel?.closeFuture.get()
                    }
                }
                var iterator = dialing.makeAsyncIterator()
                _ = await iterator.next()
                return clients
            }
            for client in clients { await client.value }
        }
    }

    @Test("A relay carries every byte, and ends when the sending side does", arguments: [0, 1, 20_000_000])
    func relaysToTheLastByte(count: Int) async throws {
        let received = try await relay { sender in
            var remaining = count
            while remaining > 0 {
                let size = min(remaining, 65_536)
                try await sender.write(ByteBuffer(repeating: 0xA5, count: size))
                remaining -= size
            }
        }
        #expect(received == count)
    }

    /// `writer` stands in for the source's hypervisor; the return value is what
    /// the target's hypervisor read before its socket was closed.
    private func relay(
        _ writer: @escaping @Sendable (NIOAsyncChannelOutboundWriter<ByteBuffer>) async throws -> Void
    ) async throws -> Int {
        let pki = try PinningTestPKI()
        let directory = "/tmp/peer-\(UUID().uuidString.prefix(8))"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let (source, target) = (directory + "/out.sock", directory + "/in.sock")

        let hypervisor = try await ServerBootstrap(group: Self.group).bind(unixDomainSocketPath: target) { channel in
            channel.eventLoop.makeCompletedFuture { try AcceptedConnection(wrapping: channel) }
        }
        let reading = Task {
            try await hypervisor.executeThenClose { accepted in
                for try await connection in accepted {
                    return try await connection.claim().executeThenClose { inbound, _ in
                        var count = 0
                        for try await chunk in inbound { count += chunk.readableBytes }
                        return count
                    }
                }
                return -1
            }
        }
        try await withListener(
            pki, expecting: [Self.agentID],
            handler: { stream in
                guard (try? await stream.receive()) != nil else { return }
                try? await stream.send(Data())
                try? await SPIFFEPeerLink.relayConnected(to: target, peer: stream, on: Self.group)
            }
        ) { endpoint in
            try await SPIFFEPeerLink.dial(
                endpoint, expectedPeer: Self.rogueID, svid: pki.agentSVID, on: Self.group, logger: Self.logger
            ) { stream in
                try await stream.send(Data())
                _ = try await stream.receive()
                let (listening, ready) = AsyncStream.makeStream(of: Void.self)
                let writing = Task {
                    var iterator = listening.makeAsyncIterator()
                    _ = await iterator.next()
                    let channel = try await ClientBootstrap(group: Self.group).connect(unixDomainSocketPath: source) {
                        channel in
                        channel.eventLoop.makeCompletedFuture {
                            try NIOAsyncChannel<ByteBuffer, ByteBuffer>(wrappingChannelSynchronously: channel)
                        }
                    }
                    try await channel.executeThenClose { _, outbound in
                        try await writer(outbound)
                        try await channel.channel.writeAndFlush(ByteBuffer()).get()
                    }
                }
                try await SPIFFEPeerLink.relayAccepted(
                    at: source, peer: stream, on: Self.group, listening: { ready.yield() })
                try await writing.value
            }
            // The listener closes with this body, and would cut short what it
            // is still passing on.
            _ = await reading.result
        }
        return try await reading.value
    }
}
