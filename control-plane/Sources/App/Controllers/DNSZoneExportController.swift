import Crypto
import Foundation
import Vapor

/// `GET /dns-export/zones`: the zones outside clients may resolve, held open
/// until one changes (STR-427, ADR 0016).
///
/// The same shape as `AgentDesiredStateController`: a request without
/// `If-None-Match` is answered at once, and one whose zones are current parks
/// until the desired-state doorbell rings or its hold window ends in `304`.
///
/// `?serialsAbove=<serial>` asks for higher serials than that one, for an exporter
/// whose files are ahead of a restored database.
///
/// The caller presents `DNS_EXPORT_TOKEN`, a deployment secret that opens this
/// endpoint and nothing else. It is not an IAM principal: the exporter is part of
/// the deployment, and reads zones across every organization, which no role can
/// grant.
struct DNSZoneExportController: RouteCollection {
    static let path = "/dns-export/zones"

    /// The least time between two renders for one request. The doorbell rings
    /// for every change in the fleet, and most of them touch no exported zone.
    static let renderInterval: Duration = .seconds(1)

    /// Every exporter shares one parking key, and an upgrade can briefly double
    /// the usual one or two.
    static let maxParkedPolls = 16

    func boot(routes: any RoutesBuilder) throws {
        routes.get("dns-export", "zones", use: poll)
    }

    @Sendable
    func poll(req: Request) async throws -> Response {
        try Self.authenticate(req)

        let registry = req.application.desiredStatePollRegistry
        let serialsAbove = try req.query.get(UInt32?.self, at: "serialsAbove")
        let ifNoneMatch = req.headers.first(name: .ifNoneMatch)
        let clock = ContinuousClock()
        let deadline = clock.now + req.application.nextDesiredStatePollHoldWindow()

        while true {
            // Read before rendering, so a ring that lands while the zones are
            // being read is not lost to the gap before this request parks.
            let ringCount = await registry.ringCount
            let renderedAt = clock.now
            let export = try await DNSZoneExport.current(
                on: req.db, serialsAbove: serialsAbove, logger: req.logger)
            let etag = export.etag
            if ifNoneMatch != etag {
                let response = try await export.encodeResponse(for: req)
                return Self.stamped(response, etag: etag)
            }
            if clock.now < deadline {
                let outcome = await registry.waitForAnyRing(
                    after: ringCount, until: deadline, limit: Self.maxParkedPolls)
                if outcome == .refused { await registry.idle(until: deadline) }
                if await registry.isStopping {
                    return Self.stamped(Response(status: .notModified), etag: etag)
                }
                try? await Task.sleep(until: min(deadline, renderedAt + Self.renderInterval), clock: clock)
            }
            if Task.isCancelled || clock.now >= deadline {
                return Self.stamped(Response(status: .notModified), etag: etag)
            }
        }
    }

    private static func authenticate(_ req: Request) throws {
        guard let expected = req.application.controlPlaneConfiguration.string(.dnsExportToken), !expected.isEmpty
        else {
            throw Abort(.notFound, reason: "DNS export is off: DNS_EXPORT_TOKEN is not set on the control plane")
        }
        // Digests compare in constant time, and hide the secret's length.
        guard let presented = req.headers.bearerAuthorization?.token,
            SHA256.hash(data: Data(presented.utf8)) == SHA256.hash(data: Data(expected.utf8))
        else {
            throw Abort(.unauthorized, reason: "The DNS export token is missing or wrong")
        }
    }

    private static func stamped(_ response: Response, etag: String) -> Response {
        response.headers.replaceOrAdd(name: .eTag, value: etag)
        response.headers.cacheControl = HTTPHeaders.CacheControl(noStore: true)
        return response
    }
}
