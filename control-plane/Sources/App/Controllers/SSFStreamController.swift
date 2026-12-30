import Fluent
import Foundation
import SwiftSSF
import Vapor

/// Shared Signals Framework receiver API (issue #38).
///
/// Org-scoped stream management. Reads decide `ssf:read` and mutations
/// `ssf:manage`, both on the organization (STR-410):
/// - `GET/POST  /api/organizations/:organizationID/ssf-streams`
/// - `GET/PUT/DELETE /api/organizations/:organizationID/ssf-streams/:streamID`
/// - `POST .../:streamID/register` — create the stream at the transmitter;
///   for push streams the response carries the inbound bearer token, shown once.
/// - `POST .../:streamID/verify` — request a verification event.
/// - `GET  .../:streamID/status` — transmitter-side stream status.
/// - `POST .../:streamID/poll` — drain a poll stream immediately.
///
/// Plus the public RFC 8935 push delivery endpoint (exempt from session auth
/// in `AuthorizationMiddleware`; authenticated in-handler with the per-stream
/// bearer token):
/// - `POST /ssf/events/:streamID`
struct SSFStreamController: RouteCollection {
    func boot(routes: RoutesBuilder) throws {
        let streams = routes.grouped("api", "organizations", ":organizationID", "ssf-streams")
        streams.get(use: list)
        streams.post(use: create)
        streams.group(":streamID") { stream in
            stream.get(use: get)
            stream.put(use: update)
            stream.delete(use: delete)
            stream.post("register", use: register)
            stream.post("verify", use: verify)
            stream.get("status", use: status)
            stream.post("poll", use: pollNow)
        }

        // RFC 8935: transmitters POST SETs here with Content-Type
        // application/secevent+jwt and the stream's bearer token.
        routes.on(.POST, "ssf", "events", ":streamID", body: .collect(maxSize: "1mb"), use: receivePush)
    }

    // MARK: - CRUD

    func list(req: Request) async throws -> [SSFStreamResponse] {
        let organizationID = try await authorizedOrganizationID("ssf:read", on: req)

        let streams = try await SSFStream.query(on: req.db)
            .filter(\.$organization.$id == organizationID)
            .sort(\.$createdAt)
            .all()
        return streams.map { response(for: $0, on: req) }
    }

    func create(req: Request) async throws -> Response {
        let organizationID = try await authorizedOrganizationID("ssf:manage", on: req)
        let request = try req.content.decodeValidated(CreateSSFStreamRequest.self)
        try SSFValidation.validateTransmitterURL(
            request.transmitterURL, configuration: req.controlPlaneConfiguration)

        let stream = SSFStream(
            organizationID: organizationID,
            name: request.name,
            description: request.description,
            transmitterURL: request.transmitterURL,
            authToken: try request.authToken.map { try req.secretsEncryption.encrypt($0) },
            expectedIssuer: request.expectedIssuer,
            expectedAudience: request.expectedAudience ?? [],
            deliveryMethod: request.deliveryMethod,
            eventsRequested: request.eventsRequested ?? [],
            createdByID: req.actingUserID
        )
        try await req.db.transaction { db in
            // Two identical streams would apply each of the transmitter's
            // signals twice.
            guard try await Organization.lockRow(organizationID, on: db) else {
                throw Abort(.notFound, reason: "Organization not found")
            }
            let existing = try await SSFStream.query(on: db)
                .filter(\.$organization.$id == organizationID)
                .filter(\.$transmitterURL == request.transmitterURL)
                .all()
            guard
                !existing.contains(where: {
                    $0.deliveryMethod == stream.deliveryMethod && $0.expectedIssuer == stream.expectedIssuer
                        && $0.expectedAudience == stream.expectedAudience
                        && $0.eventsRequested == stream.eventsRequested
                })
            else {
                throw Abort(.conflict, reason: "This organization already has the same stream")
            }
            try await stream.save(on: db)
        }

        let body = response(for: stream, on: req)
        let response = Response(status: .created)
        try response.content.encode(body)
        return response
    }

    func get(req: Request) async throws -> SSFStreamResponse {
        let stream = try await authorizedStream("ssf:read", on: req)
        return response(for: stream, on: req)
    }

    func update(req: Request) async throws -> SSFStreamResponse {
        let stream = try await authorizedStream("ssf:manage", on: req)

        let request = try req.content.decodeValidated(UpdateSSFStreamRequest.self)
        if let name = request.name { stream.name = name }
        if let description = request.description { stream.description = description }
        if let authToken = request.authToken {
            stream.authToken = try req.secretsEncryption.encrypt(authToken)
        }
        if let expectedIssuer = request.expectedIssuer { stream.expectedIssuer = expectedIssuer }
        if let expectedAudience = request.expectedAudience {
            stream.expectedAudienceArray = expectedAudience
        }
        if let eventsRequested = request.eventsRequested {
            stream.eventsRequestedArray = eventsRequested
        }
        if let enabled = request.enabled { stream.enabled = enabled }
        try await stream.save(on: req.db)

        // The receiver caches transmitter metadata and verification settings.
        await req.application.ssf.invalidateReceiver(for: try stream.requireID())
        return response(for: stream, on: req)
    }

    func delete(req: Request) async throws -> HTTPStatus {
        let stream = try await authorizedStream("ssf:manage", on: req)

        await req.application.ssf.deleteRemoteStream(stream)
        await req.application.ssf.invalidateReceiver(for: try stream.requireID())
        try await stream.delete(on: req.db)
        return .noContent
    }

    // MARK: - Transmitter actions

    func register(req: Request) async throws -> RegisterSSFStreamResponse {
        let stream = try await authorizedStream("ssf:manage", on: req)
        guard stream.enabled else {
            throw Abort(.conflict, reason: "Stream is disabled")
        }

        let pushToken = try await req.application.ssf.registerStream(stream, on: req.db)
        return RegisterSSFStreamResponse(stream: response(for: stream, on: req), pushToken: pushToken)
    }

    func verify(req: Request) async throws -> HTTPStatus {
        let stream = try await authorizedStream("ssf:manage", on: req)
        try await req.application.ssf.requestVerification(of: stream)
        return .accepted
    }

    func status(req: Request) async throws -> SSFStreamStatusResponse {
        let stream = try await authorizedStream("ssf:read", on: req)
        let status = try await req.application.ssf.streamStatus(of: stream)
        return SSFStreamStatusResponse(
            remoteStreamID: status.stream_id,
            status: status.status.rawValue,
            reason: status.reason
        )
    }

    func pollNow(req: Request) async throws -> SSFPollResultResponse {
        let stream = try await authorizedStream("ssf:manage", on: req)
        let ssf = req.application.ssf
        do {
            return try await ssf.pollStream(stream, on: req.db)
        } catch {
            throw await ssf.transmitterFailure(error)
        }
    }

    // MARK: - RFC 8935 push delivery

    func receivePush(req: Request) async throws -> Response {
        guard let streamIDParam = req.parameters.get("streamID"),
            let streamID = UUID(uuidString: streamIDParam),
            let stream = try await SSFStream.find(streamID, on: req.db)
        else {
            return setErrorResponse(.notFound, err: "invalid_request", description: "Unknown stream")
        }

        // Requiring a remote registration also guarantees the push token is
        // current: unregistering clears both together.
        guard stream.enabled, stream.deliveryMethodValue == .push, stream.remoteStreamID != nil
        else {
            return setErrorResponse(
                .notFound, err: "invalid_request",
                description: "Stream does not accept push delivery")
        }

        guard let bearer = req.headers.bearerAuthorization?.token,
            stream.matchesPushToken(bearer)
        else {
            return setErrorResponse(
                .unauthorized, err: "authentication_failed",
                description: "Invalid or missing bearer token")
        }

        guard let contentType = req.headers.contentType,
            contentType.type == "application", contentType.subType == "secevent+jwt"
        else {
            return setErrorResponse(
                .badRequest, err: "invalid_request",
                description: "Content-Type must be application/secevent+jwt")
        }

        guard let body = req.body.string, !body.isEmpty else {
            return setErrorResponse(
                .badRequest, err: "invalid_request", description: "Empty request body")
        }

        do {
            try await req.application.ssf.processInboundToken(
                body.trimmingCharacters(in: .whitespacesAndNewlines), stream: stream)
            return Response(status: .accepted)
        } catch let error as SSFError {
            let status = SETErrorStatus(reporting: error)
            return setErrorResponse(
                .badRequest, err: status.err, description: status.description)
        }
    }

    private func setErrorResponse(
        _ status: HTTPStatus, err: String, description: String?
    ) -> Response {
        struct SETErrorBody: Content {
            let err: String
            let description: String?
        }
        let response = Response(status: status)
        try? response.content.encode(SETErrorBody(err: err, description: description), as: .json)
        return response
    }

    // MARK: - Helpers

    private func requireOrganizationID(_ req: Request) throws -> UUID {
        guard let raw = req.parameters.get("organizationID"), let id = UUID(uuidString: raw) else {
            throw Abort(.badRequest, reason: "Invalid organization ID")
        }
        return id
    }

    /// The path's organization, once the caller may `action` on it.
    private func authorizedOrganizationID(_ action: String, on req: Request) async throws -> UUID {
        let organizationID = try requireOrganizationID(req)
        try await OrganizationAccessService.requireOrganizationAction(
            action, organizationID: organizationID, on: req)
        return organizationID
    }

    /// The path's stream, once the caller may `action` on its organization.
    /// Authorizing first keeps a refused caller from telling a real stream id
    /// from a made-up one.
    private func authorizedStream(_ action: String, on req: Request) async throws -> SSFStream {
        let organizationID = try await authorizedOrganizationID(action, on: req)
        guard let raw = req.parameters.get("streamID"), let id = UUID(uuidString: raw) else {
            throw Abort(.badRequest, reason: "Invalid stream ID")
        }
        guard
            let stream = try await SSFStream.query(on: req.db)
                .filter(\.$id == id)
                .filter(\.$organization.$id == organizationID)
                .first()
        else {
            throw Abort(.notFound, reason: "SSF stream not found")
        }
        return stream
    }

    private func response(for stream: SSFStream, on req: Request) -> SSFStreamResponse {
        let pushEndpoint =
            stream.deliveryMethodValue == .push
            ? stream.id.flatMap {
                SSFService.pushEndpointURL(
                    for: $0, configuration: req.controlPlaneConfiguration)
            } : nil
        return SSFStreamResponse(from: stream, pushEndpoint: pushEndpoint)
    }
}

struct RegisterSSFStreamResponse: Content {
    let stream: SSFStreamResponse
    /// Inbound push bearer token, present only for push streams and only in
    /// this response — it is stored hashed.
    let pushToken: String?
}
