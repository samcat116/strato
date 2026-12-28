import Crypto
import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2Posix
import GRPCProtobuf
import Logging
import Testing
import X509

@testable import StratoAgentSPIFFE

/// Tests for the SPIFFE Workload API client (issue #191): protobuf/DER to
/// PEM-based SVID conversion, fetching and rotation-watching against an
/// in-process fake Workload API server over a Unix domain socket, and the
/// SVIDManager rotation flow that consumes it.
@Suite("Workload API SPIFFE Client")
struct WorkloadAPIClientTests {

    private static let testLogger = Logger(label: "test.workload-api")

    @Test("Malformed Workload API DER is reported as an agent parse error")
    func rejectsMalformedDER() throws {
        let pki = try SPIFFETestPKI()
        var response = try pki.makeSVIDResponse(
            spiffeURI: "spiffe://strato.local/agent/agent-1",
            notValidAfter: Date().addingTimeInterval(1800))
        response.svids[0].x509Svid = Data([0x30, 0x10, 0x00])
        do {
            _ = try WorkloadAPIConversion.makeSVID(from: response)
            Issue.record("Expected the truncated chain to fail")
        } catch SPIFFEError.parseError(let message) {
            #expect(message == "Malformed DER: value at offset 0 exceeds buffer")
        }
    }

    @Test("Agent conversion preserves the hint even without an inline bundle")
    func keepsHintWithEmptyBundle() throws {
        let pki = try SPIFFETestPKI()
        var response = try pki.makeSVIDResponse(
            spiffeURI: "spiffe://strato.local/agent/agent-1",
            notValidAfter: Date().addingTimeInterval(1800))
        response.svids[0].bundle = Data()
        response.svids[0].hint = "external"

        let svid = try WorkloadAPIConversion.makeSVID(from: response)
        #expect(svid.trustBundle.isEmpty)
        #expect(svid.hint == "external")
    }

    // MARK: - Proto -> SVID conversion

    @Test("Converts an X509SVIDResponse to a PEM-based SVID")
    func convertsSVIDResponse() throws {
        let pki = try SPIFFETestPKI()
        let expiry = Date().addingTimeInterval(1800)
        let response = try pki.makeSVIDResponse(
            spiffeURI: "spiffe://strato.local/agent/agent-1",
            notValidAfter: expiry
        )

        let svid = try WorkloadAPIConversion.makeSVID(from: response)

        #expect(svid.spiffeID.uri == "spiffe://strato.local/agent/agent-1")
        // Chain contains leaf + CA, leaf first
        #expect(svid.certificateChain.count == 2)
        #expect(svid.certificateChain[0].hasPrefix("-----BEGIN CERTIFICATE-----"))
        #expect(svid.privateKey.hasPrefix("-----BEGIN PRIVATE KEY-----"))
        #expect(svid.trustBundle.count == 1)
        #expect(abs(svid.expiresAt.timeIntervalSince(expiry)) < 2)
        #expect(svid.hint == nil)

        // The PEM output must round-trip through a real X.509 parser
        let leaf = try Certificate(pemEncoded: svid.certificateChain[0])
        let leafExpiry = leaf.notValidAfter
        #expect(abs(leafExpiry.timeIntervalSince(expiry)) < 2)
    }

    @Test("Conversion output is accepted by NIOSSL for mTLS configuration")
    func conversionOutputBuildsTLSConfig() throws {
        let pki = try SPIFFETestPKI()
        let response = try pki.makeSVIDResponse(
            spiffeURI: "spiffe://strato.local/agent/agent-1",
            notValidAfter: Date().addingTimeInterval(1800)
        )
        let svid = try WorkloadAPIConversion.makeSVID(from: response)

        // Throws if NIOSSL rejects any of the generated PEM blocks
        let config = try SPIFFETLSConfig.makeClientConfiguration(svid: svid)
        #expect(config.certificateVerification == .noHostnameVerification)
    }

    @Test("Response without SVIDs raises noSVIDAvailable")
    func emptyResponseThrows() {
        let response = Workload_X509SVIDResponse()
        #expect(throws: SPIFFEError.self) {
            _ = try WorkloadAPIConversion.makeSVID(from: response)
        }
    }

    // MARK: - Against a fake Workload API server

    @Test("Fetches the initial SVID over a Unix domain socket", .timeLimit(.minutes(1)))
    func fetchesInitialSVID() async throws {
        let pki = try SPIFFETestPKI()
        let expiry = Date().addingTimeInterval(1800)
        let response = try pki.makeSVIDResponse(
            spiffeURI: "spiffe://strato.local/agent/agent-1",
            notValidAfter: expiry
        )

        try await withFakeWorkloadAPI(responses: [response]) { socketPath in
            let client = WorkloadAPISPIFFEClient(socketPath: socketPath, logger: Self.testLogger)
            let svid = try await client.fetchX509SVID()
            #expect(svid.spiffeID.uri == "spiffe://strato.local/agent/agent-1")
            #expect(abs(svid.expiresAt.timeIntervalSince(expiry)) < 2)
            await client.close()
        }
    }

    @Test("Watch stream delivers rotated SVIDs", .timeLimit(.minutes(1)))
    func watchDeliversRotation() async throws {
        let pki = try SPIFFETestPKI()
        let firstExpiry = Date().addingTimeInterval(600)
        let secondExpiry = Date().addingTimeInterval(3600)
        let responses = [
            try pki.makeSVIDResponse(
                spiffeURI: "spiffe://strato.local/agent/agent-1", notValidAfter: firstExpiry),
            try pki.makeSVIDResponse(
                spiffeURI: "spiffe://strato.local/agent/agent-1", notValidAfter: secondExpiry),
        ]

        try await withFakeWorkloadAPI(responses: responses, pauseBetween: .milliseconds(50)) { socketPath in
            let client = WorkloadAPISPIFFEClient(
                socketPath: socketPath,
                logger: Self.testLogger,
                watchRetryDelay: .milliseconds(100)
            )

            var iterator = client.watchX509SVID().makeAsyncIterator()
            let first = try #require(await iterator.next())
            let second = try #require(await iterator.next())

            #expect(abs(first.expiresAt.timeIntervalSince(firstExpiry)) < 2)
            #expect(abs(second.expiresAt.timeIntervalSince(secondExpiry)) < 2)
            await client.close()
        }
    }

    @Test("Missing socket raises workloadAPIUnavailable")
    func missingSocketThrows() async {
        let client = WorkloadAPISPIFFEClient(
            socketPath: "/tmp/strato-test-nonexistent-\(UUID().uuidString.prefix(8)).sock",
            logger: Self.testLogger
        )
        await #expect(throws: SPIFFEError.self) {
            _ = try await client.fetchX509SVID()
        }
    }

    // MARK: - SVIDManager rotation

    @Test("SVIDManager applies rotated SVIDs and notifies callbacks", .timeLimit(.minutes(1)))
    func svidManagerHandlesRotation() async throws {
        let pki = try SPIFFETestPKI()
        let initial = try WorkloadAPIConversion.makeSVID(
            from: pki.makeSVIDResponse(
                spiffeURI: "spiffe://strato.local/agent/agent-1",
                notValidAfter: Date().addingTimeInterval(600)))
        let rotatedExpiry = Date().addingTimeInterval(3600)
        let rotated = try WorkloadAPIConversion.makeSVID(
            from: pki.makeSVIDResponse(
                spiffeURI: "spiffe://strato.local/agent/agent-1",
                notValidAfter: rotatedExpiry))

        let mock = MockSPIFFEClient(initial: initial)
        let manager = SVIDManager(client: mock, logger: Self.testLogger)
        try await manager.start()

        let (events, eventsContinuation) = AsyncStream.makeStream(of: X509SVID.self)
        await manager.onRotation { svid in
            eventsContinuation.yield(svid)
        }

        mock.pushRotation(rotated)

        var iterator = events.makeAsyncIterator()
        let received = try #require(await iterator.next())
        #expect(abs(received.expiresAt.timeIntervalSince(rotatedExpiry)) < 2)

        // The manager's current SVID and TLS config must reflect the rotation
        let current = try await manager.getSVID()
        #expect(abs(current.expiresAt.timeIntervalSince(rotatedExpiry)) < 2)
        _ = try await manager.getTLSConfiguration()

        await manager.stop()
    }

    @Test("SVIDManager keeps the working identity when a rotated one cannot serve TLS", .timeLimit(.minutes(1)))
    func svidManagerRefusesUnusableRotation() async throws {
        let pki = try SPIFFETestPKI()
        func svid(expiresIn seconds: TimeInterval) throws -> X509SVID {
            try WorkloadAPIConversion.makeSVID(
                from: pki.makeSVIDResponse(
                    spiffeURI: "spiffe://strato.local/agent/agent-1",
                    notValidAfter: Date().addingTimeInterval(seconds)))
        }
        let initial = try svid(expiresIn: 600)
        let source = try svid(expiresIn: 1800)
        let unusable = X509SVID(
            spiffeID: source.spiffeID, certificateChain: source.certificateChain,
            privateKey: "not a key", trustBundle: source.trustBundle, expiresAt: source.expiresAt)
        let usable = try svid(expiresIn: 3600)

        let mock = MockSPIFFEClient(initial: initial)
        let manager = SVIDManager(client: mock, logger: Self.testLogger)
        try await manager.start()
        let (events, eventsContinuation) = AsyncStream.makeStream(of: Date?.self)
        await manager.onRotation { [weak manager] _ in
            eventsContinuation.yield(try? await manager?.getSVID().expiresAt)
        }

        // Rotations are handled in order, so the first one reported being the
        // second one pushed proves that the unusable one was passed over.
        mock.pushRotation(unusable)
        mock.pushRotation(usable)
        var iterator = events.makeAsyncIterator()
        #expect(try #require(await iterator.next()) == usable.expiresAt)

        await manager.stop()
    }

    // MARK: - Fake server plumbing

    /// Run `body` with a fake Workload API gRPC server listening on a fresh
    /// Unix domain socket. Each FetchX509SVID call streams `responses` in order
    /// (pausing between them), mimicking SPIRE's initial-then-rotated delivery.
    private func withFakeWorkloadAPI(
        responses: [Workload_X509SVIDResponse],
        pauseBetween: Duration = .zero,
        _ body: @Sendable @escaping (String) async throws -> Void
    ) async throws {
        // Keep the path short: UDS paths have a ~104 byte limit
        let socketPath = "/tmp/strato-wl-\(UUID().uuidString.prefix(8)).sock"
        defer { try? FileManager.default.removeItem(atPath: socketPath) }

        let transport = HTTP2ServerTransport.Posix(
            address: .unixDomainSocket(path: socketPath),
            transportSecurity: .plaintext
        )
        let service = FakeWorkloadAPIService(responses: responses, pauseBetween: pauseBetween)

        try await withGRPCServer(transport: transport, services: [service]) { _ in
            // Wait for the listener to bind before letting the client connect
            _ = try await transport.listeningAddress
            try await body(socketPath)
        }
    }
}

// MARK: - Fake Workload API service

/// Minimal SpiffeWorkloadAPI implementation: streams a fixed list of SVID
/// responses to every FetchX509SVID call.
private struct FakeWorkloadAPIService: RegistrableRPCService {
    let responses: [Workload_X509SVIDResponse]
    let pauseBetween: Duration

    func registerMethods<Transport: ServerTransport>(with router: inout RPCRouter<Transport>) {
        router.registerHandler(
            forMethod: MethodDescriptor(
                service: ServiceDescriptor(fullyQualifiedService: "SpiffeWorkloadAPI"),
                method: "FetchX509SVID"
            ),
            deserializer: ProtobufDeserializer<Workload_X509SVIDRequest>(),
            serializer: ProtobufSerializer<Workload_X509SVIDResponse>()
        ) { request, _ in
            // Per the SPIFFE spec, servers must reject calls lacking this header
            guard request.metadata["workload.spiffe.io"].contains("true") else {
                throw RPCError(code: .invalidArgument, message: "security header missing")
            }
            let responses = self.responses
            let pause = self.pauseBetween
            return StreamingServerResponse { writer in
                for (index, response) in responses.enumerated() {
                    if index > 0 {
                        try await Task.sleep(for: pause)
                    }
                    try await writer.write(response)
                }
                return [:]
            }
        }
    }
}

// MARK: - Mock SPIFFE client

/// SPIFFEClientProtocol stub with an externally driven rotation stream.
private final class MockSPIFFEClient: SPIFFEClientProtocol, Sendable {
    private let initial: X509SVID
    private let stream: AsyncStream<X509SVID>
    private let continuation: AsyncStream<X509SVID>.Continuation

    init(initial: X509SVID) {
        self.initial = initial
        (self.stream, self.continuation) = AsyncStream.makeStream(of: X509SVID.self)
    }

    func fetchX509SVID() async throws -> X509SVID { initial }

    nonisolated func watchX509SVID() -> AsyncStream<X509SVID> { stream }

    func close() async {}

    func pushRotation(_ svid: X509SVID) {
        continuation.yield(svid)
    }
}
