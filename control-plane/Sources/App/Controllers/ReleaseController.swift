import Vapor

/// `/api/release`: the running version, whether a newer release exists, and what
/// updating to it would do to each host.
/// For system administrators, who are the ones that can update Strato.
struct ReleaseController: RouteCollection {
    func boot(routes: RoutesBuilder) throws {
        let release = routes.grouped("api", "release")
        release.get(use: show)
        release.get("hosts", use: hosts)
        release.post("actions", "check-hosts", use: checkHosts)
    }

    func hosts(req: Request) async throws -> ReleaseHostsResponse {
        try await req.requirePlatformAction("platform:readRelease")
        return try await HostUpdatePreviewService(app: req.application).hosts(on: req.db)
    }

    /// Changes nothing on the hosts. The answers appear in `GET /api/release/hosts`.
    func checkHosts(req: Request) async throws -> Response {
        try await req.requirePlatformAction("platform:checkRelease")
        let service = HostUpdatePreviewService(app: req.application)
        try await service.requestAll(on: req.db)
        return try await service.hosts(on: req.db).encodeResponse(status: .accepted, for: req)
    }

    func show(req: Request) async throws -> ReleaseResponse {
        try await req.requirePlatformAction("platform:readRelease")
        let check = req.application.releaseCheck
        let finding = await check?.current()
        return ReleaseResponse(
            currentVersion: BuildInfo.version(configuration: req.controlPlaneConfiguration),
            checkEnabled: check?.isEnabled ?? false,
            checkedAt: finding?.checkedAt,
            latestRelease: finding?.latest,
            updateAvailable: finding?.updateAvailable ?? false)
    }
}

struct ReleaseResponse: Content {
    let currentVersion: String
    let checkEnabled: Bool
    let checkedAt: Date?
    let latestRelease: StratoRelease?
    let updateAvailable: Bool
}
