import Foundation
import Testing
@testable import StratoShared

@Suite("Success / error messages")
struct ResponseMessageTests {
    @Test func errorRoundTrip() throws {
        let decoded = try throughEnvelope(
            ErrorMessage(
                requestId: Fixtures.requestId,
                timestamp: Fixtures.timestamp,
                error: "boot failed",
                details: "qemu exited with status 1",
                code: ErrorMessage.ErrorCode.invalidToken
            )
        )
        #expect(decoded.type == .error)
        #expect(decoded._jsonError == "boot failed")
        #expect(decoded._jsonDetails == "qemu exited with status 1")
        #expect(decoded._jsonCode == "invalid_token")
    }

    /// `code` is documented as optional so peers that predate error
    /// classification still interoperate; absence must decode as nil.
    @Test func errorDecodesWithoutCode() throws {
        let decoded = try throughEnvelope(ErrorMessage(requestId: "r", error: "nope"))
        #expect(decoded._jsonError == "nope")
        #expect(decoded._jsonDetails == nil)
        #expect(decoded._jsonCode == nil)
    }
}
