import Foundation
import StratoShared
import Testing

@testable import StratoAgentCore

/// The host's record of how long a guest's credentials stay valid (STR-382).
/// Every fork of a checkpoint trusts it, so each test pins a way it could
/// otherwise claim too little.
@Suite("Sandbox credential ledger")
struct SandboxCredentialLedgerTests {
    private let sandboxId = UUID().uuidString
    /// A guest protocol that could carry identity; none ships yet.
    private let identityCapable = SandboxGuestControlProtocol.idlePolicyVersion + 1

    private func withLedger(_ body: (SandboxCredentialLedger, String) throws -> Void) throws {
        let directory = NSTemporaryDirectory() + "credential-ledger-" + UUID().uuidString
        defer { try? FileManager.default.removeItem(atPath: directory) }
        try body(SandboxCredentialLedger(directory: directory), directory)
    }

    @Test("A sandbox that was handed nothing reports the epoch, not an absence")
    func openRecordsNoneHeld() throws {
        try withLedger { ledger, _ in
            try ledger.open(sandboxId: sandboxId)
            #expect(
                ledger.notAfterForCapture(sandboxId: sandboxId, guestControlProtocolVersion: identityCapable)
                    == SandboxCredentialLedger.noneHeld)
        }
    }

    @Test("A checkpoint reports the latest expiry ever delivered, across agent restarts")
    func latestDeliveryWins() throws {
        try withLedger { ledger, directory in
            let later = Date(timeIntervalSince1970: 2_000_000_000)
            try ledger.open(sandboxId: sandboxId)
            try ledger.recordDelivery(sandboxId: sandboxId, notAfter: later)
            // A shorter-lived rotation does not retire the longer-lived key: a
            // workload may still hold it.
            try ledger.recordDelivery(sandboxId: sandboxId, notAfter: later.addingTimeInterval(-600))
            // Nor does re-creating the sandbox, whose older checkpoints remain.
            let restarted = SandboxCredentialLedger(directory: directory)
            try restarted.open(sandboxId: sandboxId)
            #expect(
                restarted.notAfterForCapture(sandboxId: sandboxId, guestControlProtocolVersion: identityCapable)
                    == later)
        }
    }

    @Test("A fractional expiry rounds up, never down")
    func fractionalExpiryRoundsUp() throws {
        try withLedger { ledger, _ in
            try ledger.recordDelivery(
                sandboxId: sandboxId, notAfter: Date(timeIntervalSince1970: 2_000_000_000.25))
            #expect(try ledger.load(sandboxId: sandboxId) == Date(timeIntervalSince1970: 2_000_000_001))
        }
    }

    @Test("A missing record is unknown for a guest that could hold a credential, and none for one that could not")
    func missingRecordDependsOnTheGuest() throws {
        try withLedger { ledger, _ in
            #expect(
                ledger.notAfterForCapture(sandboxId: sandboxId, guestControlProtocolVersion: identityCapable) == nil)
            #expect(
                ledger.notAfterForCapture(
                    sandboxId: sandboxId, guestControlProtocolVersion: SandboxGuestControlProtocol.currentVersion)
                    == SandboxCredentialLedger.noneHeld)
        }
    }

    @Test("An unreadable record stays unknown: it blocks delivery and is not reset by a re-create")
    func unreadableRecordFailsClosed() throws {
        try withLedger { ledger, directory in
            try ledger.open(sandboxId: sandboxId)
            try Data("{".utf8).write(to: URL(fileURLWithPath: directory + "/" + sandboxId + ".json"))
            try ledger.open(sandboxId: sandboxId)
            #expect(
                ledger.notAfterForCapture(
                    sandboxId: sandboxId, guestControlProtocolVersion: SandboxGuestControlProtocol.currentVersion)
                    == nil)
            #expect(throws: SandboxCredentialLedger.LedgerError.unreadable) {
                try ledger.recordDelivery(sandboxId: sandboxId, notAfter: Date(timeIntervalSince1970: 2_000_000_000))
            }
        }
    }

    @Test("Deleting the sandbox removes its record")
    func removeForgets() throws {
        try withLedger { ledger, _ in
            try ledger.open(sandboxId: sandboxId)
            try ledger.remove(sandboxId: sandboxId)
            #expect(try ledger.load(sandboxId: sandboxId) == nil)
            try ledger.remove(sandboxId: sandboxId)
        }
    }

    @Test("A failed create drops only a record that says none held")
    func failedCreateKeepsWhatItCannotRecreate() throws {
        try withLedger { ledger, directory in
            let path = directory + "/" + sandboxId + ".json"
            try ledger.open(sandboxId: sandboxId)
            try ledger.removeIfNoneHeld(sandboxId: sandboxId)
            #expect(!FileManager.default.fileExists(atPath: path))
            try ledger.removeIfNoneHeld(sandboxId: sandboxId)

            let expiry = Date(timeIntervalSince1970: 2_000_000_000)
            try ledger.recordDelivery(sandboxId: sandboxId, notAfter: expiry)
            try ledger.removeIfNoneHeld(sandboxId: sandboxId)
            #expect(try ledger.load(sandboxId: sandboxId) == expiry)

            try Data("{".utf8).write(to: URL(fileURLWithPath: path))
            try ledger.removeIfNoneHeld(sandboxId: sandboxId)
            #expect(FileManager.default.fileExists(atPath: path))
        }
    }
}
