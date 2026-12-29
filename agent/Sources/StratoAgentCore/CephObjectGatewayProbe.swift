import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOPosix
import NIOSSL
import StratoShared

/// Asks a managed cluster's S3 gateway something at its address, to see whether it
/// uses the wanted settings.
///
/// Ceph's orchestrator says which daemons run, but not with which settings, and
/// what it says can be ten minutes old.
struct CephObjectGatewayProbe {
    private static let maxAnswerBytes = 64 << 10

    let wanted: DesiredCephObjectGateway
    var timeout: TimeAmount = .seconds(10)

    /// What is still missing, or nil when the gateway answers at the wanted address
    /// and port, with the wanted certificate, and knows its name.
    func problem() async -> String? {
        let address = String(wanted.virtualAddress.prefix { $0 != "/" })
        let hasOtherCertificate = NIOLockedValueBox(false)
        do {
            // The certificate for the gateway's name comes first.
            let certificate = try NIOSSLCertificate.fromPEMBytes(Array(wanted.certificateAndKey.utf8)).first?
                .toDERBytes()
            var configuration = TLSConfiguration.makeClientConfiguration()
            configuration.certificateVerification = .noHostnameVerification
            let context = try NIOSSLContext(configuration: configuration)
            let hostname = wanted.hostname
            let channel = try await ClientBootstrap(group: .singletonMultiThreadedEventLoopGroup)
                .connectTimeout(timeout)
                .connect(to: SocketAddress(ipAddress: address, port: Int(wanted.port))) { channel in
                    channel.eventLoop.makeCompletedFuture {
                        // It has to be exactly this one, so who signed it doesn't matter.
                        let tls = try NIOSSLClientHandler(
                            context: context, serverHostname: hostname,
                            customVerificationCallback: { chain, promise in
                                let isWanted = certificate != nil && (try? chain.first?.toDERBytes()) == certificate
                                if !isWanted { hasOtherCertificate.withLockedValue { $0 = true } }
                                promise.succeed(isWanted ? .certificateVerified : .failed)
                            })
                        try channel.pipeline.syncOperations.addHandler(tls)
                        return try NIOAsyncChannel<ByteBuffer, ByteBuffer>(wrappingChannelSynchronously: channel)
                    }
                }
            let deadline = channel.channel.eventLoop.scheduleTask(in: timeout) { channel.channel.close(promise: nil) }
            defer { deadline.cancel() }
            return try await channel.executeThenClose { inbound, outbound in
                try await outbound.write(
                    ByteBuffer(string: "GET / HTTP/1.1\r\nHost: \(hostname)\r\nConnection: close\r\n\r\n"))
                var answer = ""
                for try await part in inbound {
                    answer += String(buffer: part)
                    // Without a signature, it lists no buckets for its own name.
                    if answer.contains("<ListAllMyBucketsResult") || answer.contains("<Code>AccessDenied</Code>") {
                        return nil
                    }
                    if answer.contains("<Code>NoSuchBucket</Code>") {
                        return "it doesn't go by the name \(hostname) yet"
                    }
                    if answer.utf8.count > Self.maxAnswerBytes { break }
                }
                return answer.isEmpty ? "it doesn't answer in time" : "it doesn't answer like an S3 gateway"
            }
        } catch {
            return hasOtherCertificate.withLockedValue { $0 }
                ? "it has another certificate" : "it can't be reached at \(address), port \(wanted.port)"
        }
    }
}
