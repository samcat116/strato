import Foundation
import Logging
import SPIFFEKit
import Testing

@testable import StratoAgentSPIFFE

@Suite("File-based SPIFFE client")
struct FileSPIFFEClientTests {
    @Test("a rotation caught between two file writes is delivered once it is complete", .timeLimit(.minutes(1)))
    func partialRotationIsReadAgain() async throws {
        try await withRotatingFiles { files, rotations in
            #expect(try await next(rotations).privateKey == files.first.privateKey)

            try files.write(files.second.certificateChain.joined(), to: "svid.pem")
            try await Task.sleep(for: .milliseconds(200))
            try files.write(files.second.privateKey, to: "key.pem")

            let rotated = try await next(rotations)
            #expect(rotated.certificateChain == files.second.certificateChain)
            #expect(rotated.privateKey == files.second.privateKey)
        }
    }

    @Test("a rotation whose first read fails is read again", .timeLimit(.minutes(1)))
    func failedReadIsRetried() async throws {
        try await withRotatingFiles { files, rotations in
            _ = try await next(rotations)

            try FileManager.default.removeItem(at: files.directory.appendingPathComponent("key.pem"))
            try files.write(files.second.certificateChain.joined(), to: "svid.pem")
            try await Task.sleep(for: .milliseconds(200))
            try files.write(files.second.privateKey, to: "key.pem")

            #expect(try await next(rotations).privateKey == files.second.privateKey)
        }
    }

    @Test("a new trust bundle is delivered without a new certificate", .timeLimit(.minutes(1)))
    func bundleRotationIsDelivered() async throws {
        try await withRotatingFiles { files, rotations in
            _ = try await next(rotations)

            try files.write((files.first.trustBundle + files.second.trustBundle).joined(), to: "bundle.pem")

            #expect(try await next(rotations).trustBundle.count == 2)
        }
    }

    private func next(_ rotations: AsyncStream<X509SVID>) async throws -> X509SVID {
        for await svid in rotations { return svid }
        throw SPIFFEError.noSVIDAvailable
    }

    private struct Files {
        let directory: URL
        let first: X509SVID
        let second: X509SVID

        /// Rewrites the file in place, as `spiffe-helper` does.
        func write(_ content: String, to name: String) throws {
            try content.write(to: directory.appendingPathComponent(name), atomically: false, encoding: .utf8)
        }
    }

    private func withRotatingFiles(
        _ body: (Files, AsyncStream<X509SVID>) async throws -> Void
    ) async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("file-spiffe-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let uri = "spiffe://strato.local/agent/agent-1"
        let svids = try (0..<2).map { _ in
            try WorkloadAPIConversion.makeSVID(
                from: SPIFFETestPKI().makeSVIDResponse(
                    spiffeURI: uri, notValidAfter: Date().addingTimeInterval(3600)))
        }
        let files = Files(directory: directory, first: svids[0], second: svids[1])
        try files.write(files.first.certificateChain.joined(), to: "svid.pem")
        try files.write(files.first.privateKey, to: "key.pem")
        try files.write(files.first.trustBundle.joined(), to: "bundle.pem")

        let client = FileSPIFFEClient(
            certificatePath: directory.appendingPathComponent("svid.pem").path,
            privateKeyPath: directory.appendingPathComponent("key.pem").path,
            trustBundlePath: directory.appendingPathComponent("bundle.pem").path,
            spiffeID: try #require(SPIFFEIdentity(uri: uri)),
            logger: Logger(label: "test.file-spiffe"),
            pollInterval: .milliseconds(20), retryInterval: .milliseconds(20))
        let rotations = client.watchX509SVID()
        do {
            try await body(files, rotations)
        } catch {
            await client.close()
            throw error
        }
        await client.close()
    }
}
