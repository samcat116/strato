import Foundation
import SwiftSSF
import Vapor

/// SwiftSSF's receiver requires a concrete AsyncHTTPClient and performs its
/// own discovery. Use its wire types and JWT verifier with Strato's transport
/// so the exact request (including JWKS and poll acknowledgements) is pinned.
actor GuardedSSFReceiver {
    private let app: Application
    private let config: SSFReceiverConfiguration
    private let processor = JWTProcessor()
    private var discovery: Task<TransmitterConfiguration, Error>?
    private var keyFetch: Task<JWKSet, Error>?
    private var keys: JWKSet?
    private var lastRefresh: Date?

    init(app: Application, configuration: SSFReceiverConfiguration) {
        self.app = app
        self.config = configuration
    }

    private func send(
        _ method: HTTPMethod, to url: URL, body: (any Encodable)? = nil, authenticated: Bool = true
    ) async throws -> Data {
        try SSFValidation.validateTransmitterURL(
            url.absoluteString, label: "SSF endpoint", configuration: app.controlPlaneConfiguration)
        var request = ClientRequest(method: method, url: URI(string: url.absoluteString))
        request.headers.add(name: "Accept", value: "application/json")
        if authenticated, let token = config.authToken {
            request.headers.bearerAuthorization = BearerAuthorization(token: token)
        }
        if let body {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .secondsSince1970
            request.headers.contentType = .json
            request.body = ByteBuffer(data: try encoder.encode(body))
        }
        let response = try await app.guardedHTTPClient.send(request)
        guard (200..<300).contains(response.status.code) else {
            throw SSFError.httpError(statusCode: Int(response.status.code), message: "SSF request failed")
        }
        guard let buffer = response.body else { return Data() }
        guard buffer.readableBytes <= SSFHTTPClient.maximumResponseBytes else {
            throw SSFError.serverError("SSF response exceeds size limit")
        }
        return Data(buffer: buffer)
    }

    private func decode<T: Decodable>(_ data: Data) throws -> T {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return try decoder.decode(T.self, from: data)
    }

    private func discover() async throws -> TransmitterConfiguration {
        guard var parts = URLComponents(url: config.transmitterURL, resolvingAgainstBaseURL: false) else {
            throw SSFError.configurationError("Invalid transmitter URL")
        }
        parts.path = "/.well-known/ssf-configuration" + (parts.path == "/" ? "" : parts.path)
        parts.query = nil
        parts.fragment = nil
        guard let url = parts.url else { throw SSFError.configurationError("Invalid discovery URL") }
        let metadata: TransmitterConfiguration = try await decode(send(.GET, to: url))
        for endpoint in [
            metadata.configuration_endpoint, metadata.status_endpoint, metadata.verification_endpoint,
            metadata.jwks_uri, metadata.add_subject_endpoint, metadata.remove_subject_endpoint,
        ].compactMap({ $0 }) {
            try SSFValidation.validateTransmitterURL(
                endpoint.absoluteString, label: "SSF metadata endpoint", configuration: app.controlPlaneConfiguration)
        }
        return metadata
    }

    private func metadata() async throws -> TransmitterConfiguration {
        if let discovery { return try await discovery.value }
        let task = Task { try await discover() }
        discovery = task
        do {
            return try await task.value
        } catch {
            discovery = nil
            throw error
        }
    }

    private func endpoint(_ url: URL?, streamID: String? = nil) throws -> URL {
        guard let url else { throw SSFError.missingConfiguration("Missing SSF endpoint") }
        guard let streamID else { return url }
        return url.appending(queryItems: [URLQueryItem(name: "stream_id", value: streamID)])
    }

    func createStream(
        eventsRequested: [String]?, delivery: DeliveryConfiguration, description: String?
    ) async throws -> StreamConfiguration {
        let url = try await endpoint(metadata().configuration_endpoint)
        let request = CreateStreamRequest(
            events_requested: eventsRequested, delivery: delivery, description: description)
        return try await decode(send(.POST, to: url, body: request))
    }

    func deleteStream(id: String) async throws {
        let url = try await endpoint(metadata().configuration_endpoint, streamID: id)
        _ = try await send(.DELETE, to: url)
    }

    func verifyStream(id: String, state: String) async throws {
        let url = try await endpoint(metadata().verification_endpoint)
        _ = try await send(.POST, to: url, body: VerificationRequest(stream_id: id, state: state))
    }

    func getStreamStatus(id: String) async throws -> StreamStatusResponse {
        let url = try await endpoint(metadata().status_endpoint, streamID: id)
        return try await decode(send(.GET, to: url))
    }

    /// Coalesce cold fetches and rate-limit unknown-key refreshes, as in
    /// SwiftSSF. The public key endpoint never gets the management token.
    private func fetchKeys() async throws -> JWKSet {
        if let keyFetch { return try await keyFetch.value }
        let task = Task<JWKSet, Error> {
            let url = try await endpoint(metadata().jwks_uri)
            return try await decode(send(.GET, to: url, authenticated: false))
        }
        keyFetch = task
        defer { keyFetch = nil }
        let result = try await task.value
        keys = result
        return result
    }

    private func verificationKey(for token: String) async throws -> JWTVerificationKey {
        let header = try processor.header(of: token)
        func resolve(_ set: JWKSet) throws -> JWTVerificationKey {
            let candidates = set.keys.lazy.filter {
                ($0.use == nil || $0.use == "sig") && ($0.alg == nil || $0.alg == header.alg)
                    && (header.kid == nil || $0.kid == header.kid)
            }.compactMap { try? $0.toVerificationKey() }.prefix(2)
            guard candidates.count == 1, let key = candidates.first else {
                throw SSFError.verificationKeyUnavailable("Missing or ambiguous SSF signing key")
            }
            return key
        }
        if let keys, Date().timeIntervalSince(keys.fetchedAt) < 3600 {
            do {
                return try resolve(keys)
            } catch {
                if let lastRefresh, Date().timeIntervalSince(lastRefresh) < 60 { throw error }
                lastRefresh = Date()
            }
        }
        return try await resolve(fetchKeys())
    }

    func processSecurityEventToken(_ token: String, handler: any SSFEventHandler) async throws {
        var parsed: SecurityEventToken?
        do {
            let key = config.allowUnverifiedTokens ? nil : try await verificationKey(for: token)
            let event = try processor.parseSecurityEventToken(
                token, expectedIssuer: config.expectedIssuer, expectedAudience: config.expectedAudience,
                audienceValidation: config.audienceValidation, maxAge: config.maxTokenAge,
                clockSkewLeeway: config.clockSkewLeeway, key: key)
            parsed = event
            try await handler.handleEvent(event)
        } catch {
            let failure = error as? SSFError ?? .unknown(error)
            await handler.handleError(failure, token: parsed)
            throw failure
        }
    }

    func pollEvents(endpoint: URL, handler: any SSFEventHandler) async throws -> SSFPollResultResponse {
        let request = PollRequest(maxEvents: 100, returnImmediately: true)
        let response: PollResponse = try await decode(send(.POST, to: endpoint, body: request))
        var accepted: [String] = []
        var failed: [String: SETErrorStatus] = [:]
        for (id, token) in response.sets {
            do {
                try await processSecurityEventToken(token, handler: handler)
                accepted.append(id)
            } catch {
                failed[id] = SETErrorStatus(reporting: error)
            }
        }
        if !response.sets.isEmpty {
            let ack = PollRequest(
                maxEvents: 0, returnImmediately: true, ack: accepted.isEmpty ? nil : accepted,
                setErrs: failed.isEmpty ? nil : failed)
            do {
                _ = try await send(.POST, to: endpoint, body: ack)
            } catch {
                throw SSFError.acknowledgementFailed(error)
            }
        }
        return SSFPollResultResponse(
            processed: accepted.count, failed: failed.count, moreAvailable: response.moreAvailable ?? false)
    }
}
