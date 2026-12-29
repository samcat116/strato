import AsyncHTTPClient
import Foundation
import NIOCore
import NIOFoundationCompat
import NIOPosix
import NIOSSL
import StratoShared

struct ObjectGatewayHTTPRequest: Sendable {
    var method: String
    /// With its query, percent-encoded.
    var url: String
    var headers: [String: String]
    var body: Data
}

struct ObjectGatewayHTTPResponse: Sendable {
    var status: Int
    /// What the gateway calls itself.
    var server: String?
    var body: Data
}

/// Carries requests to a gateway, so that tests can stand in for one.
protocol ObjectGatewayTransport: Sendable {
    func send(_ request: ObjectGatewayHTTPRequest) async throws -> ObjectGatewayHTTPResponse
    func close() async
}

/// One HTTP client for one pass over a gateway. It closes its connections
/// afterwards, so new certificates or addresses apply from the next pass on.
struct HTTPObjectGatewayTransport: ObjectGatewayTransport {
    private static let maxResponseBytes = 16 << 20

    private let client: HTTPClient

    /// `caCertificates` are trusted besides the host's own.
    init(caCertificates: String?) throws {
        var tls = TLSConfiguration.makeClientConfiguration()
        if let caCertificates {
            let certificates: [NIOSSLCertificate]
            do {
                certificates = try NIOSSLCertificate.fromPEMBytes(Array(caCertificates.utf8))
            } catch {
                throw ObjectGatewayError.unreachable("its CA certificates can't be read")
            }
            tls.additionalTrustRoots = [.certificates(certificates)]
        }
        var configuration = HTTPClient.Configuration(
            tlsConfiguration: tls, redirectConfiguration: .disallow,
            timeout: .init(connect: .seconds(10), read: .seconds(30)))
        // The gateway is in the site, so a proxy has no business in between.
        configuration.proxy = nil
        client = HTTPClient(eventLoopGroupProvider: .singleton, configuration: configuration)
    }

    func send(_ request: ObjectGatewayHTTPRequest) async throws -> ObjectGatewayHTTPResponse {
        var message = HTTPClientRequest(url: request.url)
        message.method = .init(rawValue: request.method)
        for (name, value) in request.headers where name != "host" { message.headers.add(name: name, value: value) }
        if !request.body.isEmpty { message.body = .bytes(ByteBuffer(data: request.body)) }
        do {
            let response = try await client.execute(message, timeout: .seconds(60))
            let body = try await response.body.collect(upTo: Self.maxResponseBytes)
            return ObjectGatewayHTTPResponse(
                status: Int(response.status.code), server: response.headers.first(name: "server"),
                body: Data(buffer: body))
        } catch {
            throw ObjectGatewayError.unreachable(Self.reason(error))
        }
    }

    func close() async { try? await client.shutdown() }

    private static func reason(_ error: any Error) -> String {
        switch error {
        case let error as HTTPClientError where error == .connectTimeout || error == .deadlineExceeded:
            "it doesn't answer in time"
        case let error as NIOConnectionError:
            "\(error.connectionErrors.first.map { "\($0.error)" } ?? "\(error)")"
        case let error as NIOSSLError:
            "its certificate isn't trusted, or TLS failed otherwise (\(error))"
        default:
            "\(error)"
        }
    }
}
