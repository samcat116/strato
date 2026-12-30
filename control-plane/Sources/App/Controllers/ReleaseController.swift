import Vapor

/// `GET /api/release`: the running version, and whether a newer release exists.
/// For system administrators, who are the ones that can update Strato.
struct ReleaseController: RouteCollection {
    func boot(routes: RoutesBuilder) throws {
        routes.grouped("api", "release").get(use: show)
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
