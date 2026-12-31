import Testing
import Foundation
@testable import StratoShared

@Suite("ImageInfo artifact set")
struct ImageInfoArtifactTests {
    @Test("Payload without typed artifacts is rejected")
    func payloadWithoutArtifactsRejected() throws {
        var info = ImageInfo(imageId: UUID(), projectId: UUID(), architecture: .arm64, artifacts: [])
        try info.validateProtocol()
        info.clearArtifacts()
        #expect(throws: AgentProtocolDecodeError.self) { try info.validateProtocol() }
    }
}
