import NIOCore
import NIOPosix
import NIOSSL
import StratoAgentSPIFFE
import StratoAgentSPIFFETestSupport
import StratoShared
import Testing

@testable import StratoAgentCore

@Suite("Asking a managed S3 gateway which settings it uses")
struct CephObjectGatewayProbeTests {
    /// Gives everyone the same answer, once the request is complete.
    private final class Answer: ChannelInboundHandler, Sendable {
        typealias InboundIn = ByteBuffer
        typealias OutboundOut = ByteBuffer
        let body: String?
        init(_ body: String?) { self.body = body }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            let request = String(buffer: unwrapInboundIn(data))
            guard let body, request.hasPrefix("GET / HTTP/1.1\r\nHost: s3.example.com\r\n") else { return }
            let answer = "HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)"
            let channel = context.channel
            context.writeAndFlush(wrapOutboundOut(ByteBuffer(string: answer))).whenComplete { _ in
                channel.close(promise: nil)
            }
        }
    }

    private static func pem(_ identity: X509SVID) -> String {
        identity.certificateChain.joined(separator: "\n") + "\n" + identity.privateKey
    }

    private static func problem(
        answering body: String?, wanted: X509SVID, served: X509SVID, timeout: TimeAmount = .seconds(10)
    ) async throws -> String? {
        let certificates = try NIOSSLCertificate.fromPEMBytes(Array(pem(served).utf8))
        let tls = try NIOSSLContext(
            configuration: .makeServerConfiguration(
                certificateChain: certificates.map { .certificate($0) },
                privateKey: .privateKey(NIOSSLPrivateKey(bytes: Array(served.privateKey.utf8), format: .pem))))
        let server = try await ServerBootstrap(group: .singletonMultiThreadedEventLoopGroup)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandlers(
                        NIOSSLServerHandler(context: tls), Answer(body))
                }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        let problem = await CephObjectGatewayProbe(
            wanted: gateway(certificate: pem(wanted), port: try #require(server.localAddress?.port)), timeout: timeout
        ).problem()
        try await server.close()
        return problem
    }

    private static func gateway(certificate: String, port: Int) -> DesiredCephObjectGateway {
        DesiredCephObjectGateway(
            revision: "7", hostname: "s3.example.com", port: Int64(port), virtualAddress: "127.0.0.1/24",
            certificateAndKey: certificate, accessKey: "ACCESS", secretKey: "SECRET", erasureCode: nil)
    }

    @Test(
        "It has to know its name",
        arguments: [
            ("<ListAllMyBucketsResult><Buckets/></ListAllMyBucketsResult>", nil),
            ("<Error><Code>AccessDenied</Code></Error>", nil),
            ("<Error><Code>NoSuchBucket</Code></Error>", "it doesn't go by the name s3.example.com yet"),
            ("<html>503 Service Unavailable</html>", "it doesn't answer like an S3 gateway"),
        ] as [(String, String?)])
    func name(body: String, expected: String?) async throws {
        let identity = try PinningTestPKI().controlPlaneSVID
        #expect(try await Self.problem(answering: body, wanted: identity, served: identity) == expected)
    }

    @Test("Another certificate of the same authority is not the wanted one")
    func certificate() async throws {
        let authority = try PinningTestPKI()
        let problem = try await Self.problem(
            answering: "<ListAllMyBucketsResult/>", wanted: authority.controlPlaneSVID, served: authority.rogueSVID)
        #expect(problem == "it has another certificate")
    }

    @Test("It gives up on a gateway that is silent or not there")
    func silence() async throws {
        let identity = try PinningTestPKI().controlPlaneSVID
        let silent = try await Self.problem(
            answering: nil, wanted: identity, served: identity, timeout: .milliseconds(500))
        #expect(silent == "it doesn't answer in time")

        let unused = try await ServerBootstrap(group: .singletonMultiThreadedEventLoopGroup)
            .bind(host: "127.0.0.1", port: 0).get()
        let port = try #require(unused.localAddress?.port)
        try await unused.close()
        let gone = await CephObjectGatewayProbe(
            wanted: Self.gateway(certificate: Self.pem(identity), port: port)
        ).problem()
        #expect(gone == "it can't be reached at 127.0.0.1, port \(port)")
    }
}
