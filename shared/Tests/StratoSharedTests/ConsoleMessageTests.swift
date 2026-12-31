import Foundation
import Testing
@testable import StratoShared

@Suite("Console operation messages")
struct ConsoleMessageTests {
    @Test func consoleConnectDefaultsToSerial() throws {
        let message = ConsoleConnectMessage(vmId: "vm-1", sessionId: "sess-1")
        #expect(message._jsonStream == .serial)
    }

    @Test func consoleConnectCarriesTheVNCStream() throws {
        let decoded = try throughEnvelope(
            ConsoleConnectMessage(
                requestId: Fixtures.requestId, timestamp: Fixtures.timestamp, vmId: "vm-1", sessionId: "sess-1",
                stream: .vnc)
        )
        #expect(decoded._jsonStream == .vnc)
    }

    @Test func consoleDataInvalidBase64YieldsNilRawData() {
        let message = ConsoleDataMessage(vmId: "vm-1", sessionId: "sess-1", data: "not base64!!!")
        #expect(message.rawData == nil)
    }
}
