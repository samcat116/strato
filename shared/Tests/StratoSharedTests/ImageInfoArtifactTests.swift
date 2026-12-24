import Testing
import Foundation
@testable import StratoShared

@Suite("ImageInfo artifact set")
struct ImageInfoArtifactTests {
    @Test("Artifact-only payload round-trips")
    func artifactPayloadRoundTrips() throws {
        let info = ImageInfo(
            imageId: UUID(), projectId: UUID(), architecture: .arm64,
            artifacts: [
                ArtifactInfo(
                    kind: .diskImage, filename: "cloud.qcow2",
                    checksum: String(repeating: "d", count: 64), size: 42,
                    downloadURL: "/download?artifact=disk-image")
            ])

        let decoded = try throughProtobuf(info)

        #expect(decoded._jsonArchitecture == .arm64)
        #expect(decoded.artifact(ofKind: .diskImage)?._jsonFilename == "cloud.qcow2")
    }

    @Test("Payload without typed artifacts is rejected")
    func payloadWithoutArtifactsRejected() throws {
        var info = ImageInfo(imageId: UUID(), projectId: UUID(), architecture: .arm64, artifacts: [])
        try info.validateProtocol()
        info.clearArtifacts()
        #expect(throws: AgentProtocolDecodeError.self) { try info.validateProtocol() }
    }
}
