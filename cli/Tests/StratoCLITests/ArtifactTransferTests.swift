import Foundation
import Testing

@testable import StratoCLICore

@Suite("Artifact transfers")
struct ArtifactTransferTests {
    @Test("A changed file cannot reach the request, even if EOF lands on a chunk boundary", arguments: [1, 2, 3])
    func changingSource(mebibytes: Int) async throws {
        try await withTemporaryDirectoryAsync { directory in
            let source = directory.appendingPathComponent("kernel")
            try Data(repeating: 42, count: 2 * 1024 * 1024).write(to: source)
            let body = try artifactFileBody(source)
            let writer = try FileHandle(forWritingTo: source)
            if mebibytes == 2 {
                try writer.write(contentsOf: Data([0]))
                // Force a distinct timestamp even on coarse-resolution filesystems.
                try FileManager.default.setAttributes(
                    [.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: source.path)
            } else {
                try writer.truncate(atOffset: UInt64(mebibytes * 1024 * 1024))
            }
            try writer.close()

            var sent = false
            do {
                try await withStagedUpload(body, in: directory) { _ in sent = true }
                Issue.record("Changed upload was accepted")
            } catch CLIError.config(let message) {
                #expect(message.contains("Upload source changed"))
            }
            #expect(!sent)
            #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["kernel"])
        }
    }
}
