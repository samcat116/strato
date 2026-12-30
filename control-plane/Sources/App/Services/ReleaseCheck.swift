import Foundation
import NIOCore
import Vapor

/// A published release of Strato.
struct StratoRelease: Content, Equatable {
    /// The release tag, such as `v1.2.3`.
    let version: String
    /// The release notes.
    let url: String
    let publishedAt: Date?

    init(version: String, publishedAt: Date?) {
        self.version = version
        self.url = "https://github.com/samcat116/strato/releases/tag/\(version)"
        self.publishedAt = publishedAt
    }
}

/// `X.Y.Z` with an optional `v` and an optional suffix, such as `v1.2.0-rc.1`.
struct ReleaseVersion: Equatable, Comparable {
    let numbers: [Int]
    /// A build before the release that its numbers name.
    let isPreview: Bool

    init?(_ text: String) {
        guard let match = text.wholeMatch(of: /v?(\d{1,9})\.(\d{1,9})\.(\d{1,9})(-[0-9A-Za-z.-]+)?(\+[0-9A-Za-z.-]+)?/),
            let major = Int(match.1), let minor = Int(match.2), let patch = Int(match.3)
        else { return nil }
        numbers = [major, minor, patch]
        isPreview = match.4 != nil
    }

    static func < (left: Self, right: Self) -> Bool {
        if left.numbers != right.numbers { return left.numbers.lexicographicallyPrecedes(right.numbers) }
        return left.isPreview && !right.isPreview
    }
}

/// Asks GitHub whether there is a newer release than the running build (#2136).
///
/// Nothing depends on the answer except a notice in the web UI, and an
/// installation may have no way to reach GitHub. So a failed check is only
/// logged, and it keeps what an earlier one found. Nothing runs in the
/// background: a check happens when a system administrator has the UI open, and
/// `RELEASE_CHECK_ENABLED=false` turns it off. Each replica keeps its own answer.
actor ReleaseCheck {
    typealias Fetch = @Sendable (_ url: String) async throws -> ClientResponse

    struct Finding: Equatable, Sendable {
        /// The newest complete release, which may be the running one or older.
        let latest: StratoRelease
        let updateAvailable: Bool
        let checkedAt: Date
    }

    static let interval: TimeInterval = 6 * 60 * 60
    static let retryInterval: TimeInterval = 60 * 60
    static let requestTimeout: TimeAmount = .seconds(5)
    static let repositoryURL = "https://api.github.com/repos/samcat116/strato"
    /// The release workflow publishes a release first and builds its files for
    /// most of an hour. Until this one is there, hosts can't update to it.
    static let requiredAsset = "agent-manifest.json"

    /// False when it is turned off, and for a local build, which has no version
    /// that could be compared.
    nonisolated let isEnabled: Bool
    private let version: String
    private let commit: String?
    private let fetch: Fetch
    private let now: @Sendable () -> Date
    private let logger: Logger

    private var finding: Finding?
    private var nextCheck = Date.distantPast
    private var running: Task<Void, Never>?

    init(
        isEnabled: Bool, version: String, gitSHA: String, logger: Logger,
        now: @escaping @Sendable () -> Date = { Date() },
        fetch: @escaping Fetch
    ) {
        self.version = version
        self.commit = Self.commit(version: version, gitSHA: gitSHA)
        self.isEnabled = isEnabled && (ReleaseVersion(version) != nil || (version != "dev" && commit != nil))
        self.logger = logger
        self.now = now
        self.fetch = fetch
    }

    /// What is known now. Asks GitHub first if the last answer is too old, once
    /// for all callers that wait.
    func current() async -> Finding? {
        guard isEnabled else { return nil }
        if now() >= nextCheck {
            let check = running ?? Task { await self.refresh() }
            running = check
            await check.value
        }
        return finding
    }

    private func refresh() async {
        defer { running = nil }
        do {
            let latest = try await latestRelease()
            finding = Finding(
                latest: latest, updateAvailable: try await isNewer(latest), checkedAt: now())
            nextCheck = now().addingTimeInterval(Self.interval)
        } catch {
            nextCheck = now().addingTimeInterval(Self.retryInterval)
            logger.info(
                "Could not check for a new Strato release. Set RELEASE_CHECK_ENABLED=false to stop checking.",
                metadata: ["error": .string(String(describing: error))])
        }
    }

    private func latestRelease() async throws -> StratoRelease {
        struct Response: Decodable {
            struct Asset: Decodable { let name: String }
            let tag_name: String
            let published_at: String?
            let assets: [Asset]
        }
        let release = try decode(Response.self, from: await fetch("\(Self.repositoryURL)/releases/latest"))
        guard ReleaseVersion(release.tag_name) != nil else {
            throw Abort(.badGateway, reason: "The latest release has no version: \(release.tag_name)")
        }
        guard release.assets.contains(where: { $0.name == Self.requiredAsset }) else {
            throw Abort(.badGateway, reason: "Release \(release.tag_name) has no \(Self.requiredAsset) yet")
        }
        return StratoRelease(
            version: release.tag_name,
            publishedAt: release.published_at.flatMap { try? Date($0, strategy: .iso8601) })
    }

    /// A release is compared by its number. A build of the main branch has none,
    /// so GitHub says whether its commit comes before the release's.
    private func isNewer(_ release: StratoRelease) async throws -> Bool {
        if let running = ReleaseVersion(version), let latest = ReleaseVersion(release.version) {
            return running < latest
        }
        guard let commit else { return false }
        struct Comparison: Decodable { let status: String }
        // The first page would list every changed file, up to megabytes.
        let response = try await fetch(
            "\(Self.repositoryURL)/compare/\(release.version)...\(commit)?per_page=1&page=2")
        // A commit that isn't in the repository, such as one of a fork.
        if response.status == .notFound { return false }
        return try decode(Comparison.self, from: response).status == "behind"
    }

    private func decode<Body: Decodable>(_ type: Body.Type, from response: ClientResponse) throws -> Body {
        guard response.status == .ok, let body = response.body else {
            throw Abort(.badGateway, reason: "GitHub answered with HTTP \(response.status.code)")
        }
        return try JSONDecoder().decode(type, from: body)
    }

    private static func commit(version: String, gitSHA: String) -> String? {
        let named = version.hasPrefix("main-") ? String(version.dropFirst(5)) : ""
        return [gitSHA, named].first { $0.wholeMatch(of: /[0-9a-f]{7,40}/) != nil }
    }
}

extension ReleaseCheck {
    static func gitHub(app: Application) -> ReleaseCheck {
        let configuration = app.controlPlaneConfiguration
        return ReleaseCheck(
            isEnabled: configuration.bool(.releaseCheckEnabled),
            version: BuildInfo.version(configuration: configuration),
            gitSHA: BuildInfo.gitSHA(configuration: configuration),
            logger: app.logger
        ) { url in
            try await app.client.get(URI(string: url)) { request in
                request.timeout = requestTimeout
                // GitHub refuses requests without a User-Agent. This one says
                // nothing about the installation.
                request.headers.replaceOrAdd(name: .userAgent, value: "strato")
                request.headers.replaceOrAdd(name: .accept, value: "application/vnd.github+json")
            }
        }
    }
}

extension Application {
    private struct ReleaseCheckKey: StorageKey {
        typealias Value = ReleaseCheck
    }

    /// Nil under `.testing`, so that no test reaches GitHub. One that needs it
    /// installs its own.
    var releaseCheck: ReleaseCheck? {
        get { storage[ReleaseCheckKey.self] }
        set { setStorageValue(ReleaseCheckKey.self, to: newValue) }
    }
}
