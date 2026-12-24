import Foundation
import Testing
@testable import StratoShared

/// The wire contract behind `ObservedVolumeState.sizeBytes` (STR-199, v38).
///
/// Absence has to mean one thing only: *this agent said nothing*. The control
/// plane reads it as "leave the recorded size alone" rather than "this volume
/// has no size", a misreading that would blank a real measurement on every
/// heartbeat, and would do it silently.
@Suite("Observed volume size wire format")
struct VolumeObservedSizeWireTests {

    /// A volume the agent could not probe is reported with the field absent, not
    /// zero. Zero is a real
    /// size, and one that would read as "this image has nothing in it".
    @Test func anUnreportedSizeIsOmittedRatherThanZeroed() throws {
        let observed = ObservedVolumeState(
            volumeId: UUID(), present: true, sizeBytes: nil, observedGeneration: 1)
        #expect(try throughProtobuf(observed)._jsonSizeBytes == nil)
    }

    @Test func areportedSizeSurvivesTheRoundTrip() throws {
        let observed = ObservedVolumeState(
            volumeId: UUID(), present: true,
            attachment: .file(path: "/v/volume.qcow2", format: .qcow2),
            sizeBytes: 1 << 30, observedGeneration: 4)
        #expect(try throughProtobuf(observed)._jsonSizeBytes == 1 << 30)
    }
}
