import AppTestSupport
import Foundation
import NIOConcurrencyHelpers
import Testing
import Vapor
import VaporTesting

@testable import App

@Suite("Check for a new release", .postgresFixture)
struct ReleaseCheckTests {
    private static let commit = "0123456789abcdef0123456789abcdef01234567"

    /// GitHub, with answers that a test sets and a list of what was asked.
    private final class GitHub: Sendable {
        struct State {
            var latest = "v1.3.0"
            var assets = ["install.sh", "agent-manifest.json"]
            var comparison: (HTTPStatus, String) = (.ok, "behind")
            var isReachable = true
            var requests: [String] = []
            var now = Date(timeIntervalSince1970: 1_800_000_000)
        }
        let state = NIOLockedValueBox(State())

        func set(_ change: (inout State) -> Void) { state.withLockedValue(change) }
        var requests: [String] { state.withLockedValue { $0.requests } }

        func check(isEnabled: Bool = true, version: String, gitSHA: String = "unknown") -> ReleaseCheck {
            ReleaseCheck(
                isEnabled: isEnabled, version: version, gitSHA: gitSHA, logger: Logger(label: "test"),
                now: { self.state.withLockedValue { $0.now } }
            ) { url in
                try self.state.withLockedValue { state in
                    state.requests.append(url)
                    guard state.isReachable else { throw Abort(.gatewayTimeout) }
                    if url.contains("/compare/") {
                        return ClientResponse(
                            status: state.comparison.0,
                            body: ByteBuffer(string: #"{"status":"\#(state.comparison.1)","files":[]}"#))
                    }
                    let assets = state.assets.map { #"{"name":"\#($0)"}"# }.joined(separator: ",")
                    return ClientResponse(
                        status: .ok,
                        body: ByteBuffer(
                            string:
                                #"{"tag_name":"\#(state.latest)","published_at":"2026-12-28T15:43:00Z","assets":[\#(assets)]}"#
                        ))
                }
            }
        }
    }

    @Test(
        "A release is newer only with a higher number",
        arguments: [
            ("v1.2.9", true), ("1.2.9", true), ("v1.3.0-rc.1", true), ("v0.10.0", true),
            ("v1.3.0", false), ("1.3.0", false), ("v1.10.0", false), ("v1.3.1", false),
        ])
    func comparesReleases(running: String, isNewer: Bool) async throws {
        let gitHub = GitHub()
        let finding = try #require(await gitHub.check(version: running, gitSHA: Self.commit).current())
        #expect(finding.updateAvailable == isNewer)
        #expect(finding.latest.version == "v1.3.0")
        #expect(finding.latest.url == "https://github.com/samcat116/strato/releases/tag/v1.3.0")
        #expect(finding.latest.publishedAt == Date(timeIntervalSince1970: 1_798_472_580))
        #expect(gitHub.requests.count == 1)
    }

    @Test(
        "A main build is compared by its commit",
        arguments: [
            ("behind", true), ("identical", false), ("ahead", false), ("diverged", false),
        ])
    func comparesMainBuilds(status: String, isNewer: Bool) async throws {
        let gitHub = GitHub()
        gitHub.set { $0.comparison = (.ok, status) }
        let finding = await gitHub.check(version: "main-0123456789ab", gitSHA: Self.commit).current()
        #expect(finding?.updateAvailable == isNewer)
        #expect(gitHub.requests.last?.contains("/compare/v1.3.0...\(Self.commit)?") == true)

        _ = await gitHub.check(version: "main-0123456789ab").current()
        #expect(gitHub.requests.last?.contains("/compare/v1.3.0...0123456789ab?") == true)
    }

    @Test("A commit that GitHub doesn't know gives no notice")
    func unknownCommit() async {
        let gitHub = GitHub()
        gitHub.set { $0.comparison = (.notFound, "") }
        let finding = await gitHub.check(version: "main", gitSHA: Self.commit).current()
        #expect(finding?.updateAvailable == false)
        #expect(finding?.latest.version == "v1.3.0")
    }

    @Test("A release whose files are still being built is not shown")
    func incompleteRelease() async {
        let gitHub = GitHub()
        gitHub.set { $0.assets = ["install.sh"] }
        let check = gitHub.check(version: "v1.2.0")
        #expect(await check.current() == nil)

        gitHub.set {
            $0.assets.append("agent-manifest.json")
            $0.now += ReleaseCheck.retryInterval
        }
        #expect(await check.current()?.updateAvailable == true)
    }

    @Test("Nothing is asked when the check is off, or for a local build")
    func turnedOff() async {
        let gitHub = GitHub()
        for check in [
            gitHub.check(isEnabled: false, version: "v1.2.0"),
            gitHub.check(version: "dev", gitSHA: Self.commit),
            gitHub.check(version: "main"),
        ] {
            #expect(!check.isEnabled)
            #expect(await check.current() == nil)
        }
        #expect(gitHub.requests.isEmpty)
    }

    @Test("Callers at the same time share one request, and its answer lasts six hours")
    func cachesAnswer() async {
        let gitHub = GitHub()
        let check = gitHub.check(version: "v1.2.0")
        await withTaskGroup { group in
            for _ in 0..<20 { group.addTask { #expect(await check.current()?.updateAvailable == true) } }
        }
        #expect(gitHub.requests.count == 1)

        gitHub.set { $0.now += ReleaseCheck.interval - 1 }
        _ = await check.current()
        #expect(gitHub.requests.count == 1)

        gitHub.set { $0.now += 1 }
        _ = await check.current()
        #expect(gitHub.requests.count == 2)
    }

    @Test("Without GitHub the last answer stays, and it is asked once an hour")
    func unreachable() async {
        let gitHub = GitHub()
        let check = gitHub.check(version: "v1.2.0")
        let found = await check.current()

        gitHub.set {
            $0.isReachable = false
            $0.now += ReleaseCheck.interval
        }
        #expect(await check.current() == found)
        #expect(await check.current() == found)
        #expect(gitHub.requests.count == 2)

        gitHub.set { $0.now += ReleaseCheck.retryInterval }
        _ = await check.current()
        #expect(gitHub.requests.count == 3)
    }

    @Test("A system administrator gets the running version and the new release, with or without GitHub")
    func endpoint() async throws {
        try await withTestApp { app in
            let admin = try await TestDataBuilder(db: app.db).createUser(
                username: "release-admin", email: "release-admin@example.com", isSystemAdmin: true)
            let token = try await admin.generateAPIKey(on: app.db)
            func answer() async throws -> ReleaseResponse {
                var answer: ReleaseResponse?
                try await app.test(.GET, "/api/release") { req in
                    req.headers.bearerAuthorization = BearerAuthorization(token: token)
                } afterResponse: { res in
                    #expect(res.status == .ok)
                    answer = try res.content.decode(ReleaseResponse.self)
                }
                return try #require(answer)
            }

            let off = try await answer()
            #expect(!off.checkEnabled && !off.updateAvailable && off.latestRelease == nil)

            let gitHub = GitHub()
            gitHub.set { $0.isReachable = false }
            app.releaseCheck = gitHub.check(version: "v1.2.0")
            let offline = try await answer()
            #expect(offline.checkEnabled && !offline.updateAvailable && offline.checkedAt == nil)

            gitHub.set {
                $0.isReachable = true
                $0.now += ReleaseCheck.retryInterval
            }
            let found = try await answer()
            #expect(found.updateAvailable)
            #expect(found.latestRelease?.version == "v1.3.0")
        }
    }
}
