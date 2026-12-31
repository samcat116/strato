import Fluent
import Foundation
import NIOCore
import StratoShared
import Testing
import Vapor

import AppTestSupport
@testable import App

/// End-to-end tests for the SVID-mTLS-authenticated image download route
/// (issue #493). Agents fetch image bytes with their SPIFFE SVID as the
/// client certificate; Envoy terminates the mTLS and forwards the verified
/// identity in `X-Forwarded-Client-Cert`, which the controller re-verifies.
///
/// These bind a real HTTP server on an ephemeral loopback port because the
/// XFCC trust check requires provenance from the pod-local sidecar: the header
/// is only accepted from a loopback peer, and Vapor's in-memory `test()`
/// harness has no remote address at all, so both the accept and reject paths
/// need a genuine socket.
@Suite("Image download over agent mTLS", .serialized, .postgresFixture)
struct ImageDownloadMTLSTests {

    /// Enable SPIRE mTLS auth without a trust bundle: with
    /// `hasTrustBundle == false` the XFCC `URI=` alone establishes identity
    /// (relying on Envoy's own verification), which is what these tests drive.
    private func enableSPIRE(on app: Application) {
        let config = SPIREServiceConfig(
            enabled: true,
            trustDomain: "strato.local"
        )
        app.spireService = SPIREService(config: config, logger: app.logger, httpClient: app.client)
    }

    /// Downloads as `identity`, or with no credential at all.
    private func download(
        _ path: String, as identity: String?, from host: String = "127.0.0.1", port: Int, on app: Application
    ) async throws -> ClientResponse {
        try await app.client.get(URI(string: "http://\(host):\(port)\(path)")) { req in
            if let identity {
                req.headers.add(
                    name: "X-Forwarded-Client-Cert", value: "URI=spiffe://strato.local/\(identity)")
            }
        }
    }

    /// Registers `name` as an agent row and grants it `image`, standing in for
    /// the desired-state sync that would have handed it the download URLs
    /// (issue #562). The route serves an agent only images it holds a grant
    /// for, so every success path here needs one.
    private func grantImage(app: Application, agentName: String, image: Image) async throws {
        let agent = try await TestDataBuilder(db: app.db).createAgent(
            named: agentName,
            hostname: "\(agentName).test",
            resources: AgentResources(
                totalCPU: 8, availableCPU: 8,
                totalMemory: 1 << 33, availableMemory: 1 << 33,
                totalDisk: 1 << 40, availableDisk: 1 << 40))
        await app.coordination.grantImageDownloads(agentId: agent.id!.uuidString, imageIds: [image.id!])
    }

    /// A ready image whose bytes live in the app's object store, plus the
    /// content the download should stream back.
    /// `suffix` distinguishes a second image in the same test (unique username,
    /// email, and object key).
    private func makeReadyImage(app: Application, suffix: String = "") async throws -> (
        project: Project, image: Image, bytes: String
    ) {
        let builder = TestDataBuilder(db: app.db)
        let user = try await builder.createUser(username: "dl-user\(suffix)", email: "dl\(suffix)@example.com")
        let org = try await builder.createOrganization(name: "DL Org\(suffix)")
        let project = try await builder.createProject(
            name: "DL Project\(suffix)", description: "image download tests", organization: org)

        let bytes = "image bytes served over agent mTLS"
        let key = "dl-tests/disk\(suffix).qcow2"
        let writer = try await app.imageObjectStore.openWriter(key: key)
        try await writer.write(ByteBuffer(string: bytes))
        try await writer.finish()

        let image = try await builder.createImage(
            project: project,
            size: Int64(bytes.utf8.count),
            uploadedBy: user,
            storagePath: key
        )
        return (project, image, bytes)
    }

    private func downloadPath(
        project: Project, image: Image, artifact: ArtifactKind = .diskImage
    ) -> String {
        "/api/projects/\(project.id!)/images/\(image.id!)/download?artifact=\(artifact.protocolValue)"
    }

    @Test("An agent SVID identity downloads an image it was assigned, and gets 404 for a kind it lacks")
    func agentIdentityDownloads() async throws {
        try await withRunningImageApp { app, port in
            self.enableSPIRE(on: app)
            let (project, image, bytes) = try await self.makeReadyImage(app: app)
            try await self.grantImage(app: app, agentName: "dl-agent", image: image)

            let response = try await self.download(
                self.downloadPath(project: project, image: image), as: "agent/dl-agent", port: port, on: app)
            #expect(response.status == .ok)
            #expect(response.body.map { String(buffer: $0) } == bytes)

            let missing = try await self.download(
                self.downloadPath(project: project, image: image, artifact: .kernel),
                as: "agent/dl-agent", port: port, on: app)
            #expect(missing.status == .notFound)
        }
    }

    @Test("Only an enrolled agent that was assigned the image may download it")
    func otherCredentialsRefused() async throws {
        try await withRunningImageApp { app, port in
            let (project, image, _) = try await self.makeReadyImage(app: app)
            let path = self.downloadPath(project: project, image: image)
            // `dl-agent` is enrolled and authenticated, but holds a claim on
            // another image only: before issue #562 any agent identity could pull
            // any ready image in any project given the UUIDs.
            let other = try await self.makeReadyImage(app: app, suffix: "-other")
            try await self.grantImage(app: app, agentName: "dl-agent", image: other.image)

            // Without SPIRE nothing an agent presents can authenticate, so this
            // is surfaced as operator misconfiguration, not 403.
            let unconfigured = try await self.download(path, as: "agent/dl-agent", port: port, on: app)
            #expect(unconfigured.status == .serviceUnavailable)

            self.enableSPIRE(on: app)
            let cases: [(identity: String?, status: HTTPStatus)] = [
                (nil, .unauthorized),
                // Trust-domain membership is not enough: the control plane's own
                // identity must not be able to pull tenant images.
                ("control-plane", .forbidden),
                // A valid SVID for a node that never registered holds no
                // placements, so it can hold no grant either.
                ("agent/never-registered", .forbidden),
                ("agent/dl-agent", .forbidden),
            ]
            for (identity, status) in cases {
                let response = try await self.download(path, as: identity, port: port, on: app)
                #expect(response.status == status, "\(identity ?? "no credential")")
            }
        }
    }

    /// Only the co-located Envoy sidecar forwards on loopback. The very same
    /// header from anywhere else is a spoofing attempt: an attacker who can reach
    /// the control plane's plain HTTP listener must not be able to mint an agent
    /// identity by setting a header.
    @Test(
        "A client certificate forwarded by a non-loopback peer is refused",
        .enabled(if: nonLoopbackIPv4() != nil, "This host has only a loopback address"))
    func xfccFromNonLoopbackPeerRefused() async throws {
        let hostIP = try #require(nonLoopbackIPv4())
        try await withRunningImageApp { app, port in
            self.enableSPIRE(on: app)
            let (project, image, _) = try await self.makeReadyImage(app: app)
            // Granted, so a rejection here can only be the provenance check.
            try await self.grantImage(app: app, agentName: "dl-agent", image: image)

            let response = try await self.download(
                self.downloadPath(project: project, image: image),
                as: "agent/dl-agent", from: hostIP, port: port, on: app)
            #expect(response.status == .forbidden)
        }
    }
}

// MARK: - Running-server harness with object-backed image storage

/// Like the agent WebSocket suites' running-app harness, plus a temp-directory
/// object store so download responses have real bytes to stream.
private func withRunningImageApp(_ test: (Application, Int) async throws -> Void) async throws {
    try await withTestApp { app in
        let tempStorage = NSTemporaryDirectory() + "strato-dl-mtls-tests-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: tempStorage, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: tempStorage) }
        app.imageObjectStore = FilesystemImageObjectStore(rootPath: tempStorage)

        // Bound on 0.0.0.0 rather than 127.0.0.1 so a test can also reach the
        // server on a non-loopback address and exercise the rejection path.
        try await app.server.start(address: .hostname("0.0.0.0", port: 0))

        // `defer` cannot hold an `await`, so the outcome is captured and
        // rethrown after the one shutdown that every path runs through —
        // leaving the server up would strand it until app teardown and invite
        // the ServeCommand deinit race.
        let outcome: Result<Void, any Error>
        do {
            let port = try #require(
                app.http.server.shared.localAddress?.port, "HTTP server did not report a bound port")
            try await test(app, port)
            outcome = .success(())
        } catch {
            outcome = .failure(error)
        }
        await app.server.shutdown()
        try outcome.get()
    }
}

/// A non-loopback IPv4 address of this host, or nil when there isn't one (a
/// network-isolated CI container). Used to prove the XFCC provenance check
/// rejects a peer that did not arrive from the pod-local sidecar.
private func nonLoopbackIPv4() -> String? {
    for device in (try? System.enumerateDevices()) ?? [] {
        guard let address = device.address, case .v4 = address, let ip = address.ipAddress else { continue }
        guard !ip.hasPrefix("127.") else { continue }
        return ip
    }
    return nil
}
