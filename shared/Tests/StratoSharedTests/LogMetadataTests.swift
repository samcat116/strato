import Testing

@testable import StratoShared

@Suite("Log metadata taxonomy")
struct LogMetadataTests {
    @Test("Guest resource kinds map to their entity identifier key")
    func guestResourceKeys() {
        #expect(
            LogMetadata.guestResourceIDKey(for: .virtualMachine)
                == LogMetadata.Key.vmID)
        #expect(
            LogMetadata.guestResourceIDKey(for: .sandbox)
                == LogMetadata.Key.sandboxID)
    }
}
