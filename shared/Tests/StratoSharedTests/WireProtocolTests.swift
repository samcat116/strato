import Foundation
import SwiftProtobuf
import Testing
import StratoShared

@Suite("Binary wire protocol")
struct WireProtocolTests {
    /// The guest pins the same number (`CONTROL_PROTOCOL_VERSION` in `sandbox-guest/init/src/protocol.rs`).
    @Test("the sandbox guest control contract is exact")
    func sandboxGuestControlContract() {
        #expect(SandboxGuestControlProtocol.currentVersion == 4)
    }

    // MARK: - Registration version negotiation

    @Test("registration protocol version survives the wire and is required")
    func registrationVersionOnWire() throws {
        let register = AgentRegisterMessage(
            agentId: "a1",
            hostname: "host",
            version: "1.2.3",
            resources: Fixtures.resources
        )
        #expect(try throughEnvelope(register).protocolOffer.major == AgentProtocolCompatibility.major)

        var missing = register
        missing.clearProtocolOffer()
        #expect(throws: (any Error).self) { try WireProtocol.encodeEnvelope(missing) }
        let malformed = try MessageEnvelope(message: missing).serializedData()
        #expect(throws: AgentProtocolDecodeError.self) { try WireProtocol.decodeEnvelope(malformed) }
    }
}
