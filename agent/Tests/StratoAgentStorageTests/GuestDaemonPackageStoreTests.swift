import Crypto
import Foundation
import Logging
import StratoShared
import Testing
@testable import StratoAgentCore

@Suite("VM daemon packages on the host")
struct GuestDaemonPackageStoreTests {
    /// Stands in for github.com.
    private actor Release {
        private(set) var requests: [URL] = []
        private var responses: [Data?]
        init(_ responses: [Data?]) { self.responses = responses }
        func answer(_ url: URL, to path: String) throws {
            requests.append(url)
            guard let data = responses.isEmpty ? nil : responses.removeFirst() else { throw URLError(.cannotFindHost) }
            try data.write(to: URL(fileURLWithPath: path))
        }
    }

    private static let content = Data("the package".utf8)
    private static let package = GuestDaemonPackage(
        daemon: "strato-guest-identity", release: "v9.9.9",
        sha256: ["x86_64": SHA256.hash(data: content).map { String(format: "%02x", $0) }.joined()])

    private func withStore(
        _ responses: [Data?], attempts: Int = 1, retryInterval: Duration = .seconds(300),
        _ body: (GuestDaemonPackageStore, Release, String) async throws -> Void
    ) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("daemon-packages-\(UUID())").path
        defer { try? FileManager.default.removeItem(atPath: root) }
        let release = Release(responses)
        let store = GuestDaemonPackageStore(
            directory: root, architecture: .x86_64, logger: Logger(label: "daemon-packages"),
            download: { try await release.answer($0, to: $1) },
            retry: TransferRetry(maxAttempts: attempts, sleep: { _ in }), retryInterval: retryInterval)
        try await body(store, release, root + "/v9.9.9/strato-guest-identity-x86_64.tar.gz")
    }

    @Test func oneDownloadServesEveryVM() async throws {
        try await withStore([Self.content]) { store, release, path in
            async let first = store.path(for: Self.package)
            async let second = store.path(for: Self.package)
            let paths = await [first, second]
            #expect(paths == [path, path])
            #expect(await store.path(for: Self.package) == path)
            #expect(
                await release.requests.map(\.absoluteString) == [
                    "https://github.com/samcat116/strato/releases/download/v9.9.9/strato-guest-identity-x86_64.tar.gz"
                ])
            let folder = (path as NSString).deletingLastPathComponent
            let files = try FileManager.default.contentsOfDirectory(atPath: folder)
            #expect(files.count == 1)
        }
    }

    @Test func aFailedOrWrongDownloadIsTriedAgain() async throws {
        try await withStore([nil, Data("wrong".utf8), Self.content], attempts: 3) { store, release, path in
            #expect(await store.path(for: Self.package) == path)
            #expect(await release.requests.count == 3)
        }
    }

    @Test func aHostWithoutInternetDoesNotAskForEveryVM() async throws {
        try await withStore([]) { store, release, path in
            #expect(await store.path(for: Self.package) == nil)
            #expect(await store.path(for: Self.package) == nil)
            #expect(await release.requests.count == 1)
            // Until an operator puts the package there.
            try Self.content.write(to: URL(fileURLWithPath: path))
            #expect(await store.path(for: Self.package) == path)
        }
    }

    @Test func aDamagedPackageIsReplaced() async throws {
        try await withStore([Self.content]) { store, _, path in
            let folder = (path as NSString).deletingLastPathComponent
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            try Data("damaged".utf8).write(to: URL(fileURLWithPath: path))
            #expect(await store.path(for: Self.package) == path)
            #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == Self.content)
        }
    }

    @Test(.timeLimit(.minutes(1))) func aSlowDownloadDoesNotHoldTheVM() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("daemon-packages-\(UUID())").path
        defer { try? FileManager.default.removeItem(atPath: root) }
        let store = GuestDaemonPackageStore(
            directory: root, architecture: .x86_64, logger: Logger(label: "daemon-packages"),
            download: { _, _ in try await Task.sleep(for: .seconds(600)) }, patience: .milliseconds(50))
        #expect(await store.path(for: Self.package) == nil)
    }

    #if os(Linux)
    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/bin/genisoimage")))
    func theSeedDiskCarriesThePackageBesideItsDocuments() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("daemon-seed-\(UUID())").path
        defer { try? FileManager.default.removeItem(atPath: root) }
        try ManagedStatePermissions.prepareVMDirectory(at: root)
        let package = root + "/strato-guest-identity-x86_64.tar.gz"
        try Self.content.write(to: URL(fileURLWithPath: package))
        let iso = root + "/cloud-init.iso"
        _ = try await CloudInitProvisioner(logger: Logger(label: "daemon-seed")).makeNoCloudISO(
            at: iso, vmId: UUID().uuidString, packages: [package])
        let listing = Process()
        let output = Pipe()
        listing.executableURL = URL(fileURLWithPath: "/usr/bin/isoinfo")
        listing.arguments = ["-R", "-f", "-i", iso]
        listing.standardOutput = output
        try listing.run()
        listing.waitUntilExit()
        let names = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .split(separator: "\n").sorted()
        #expect(names == ["/meta-data", "/strato-guest-identity-x86_64.tar.gz", "/user-data"])
        #expect(!FileManager.default.fileExists(atPath: root + "/.cloud-init-staging"))
    }
    #endif
}
