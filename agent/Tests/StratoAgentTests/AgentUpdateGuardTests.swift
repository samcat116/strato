import Foundation
import Logging
import StratoAgentTestSupport
import Synchronization
import Testing

@testable import StratoAgentCore

/// The guard with real files and records. The host and the clock are the test's.
@Suite("Update guard")
struct AgentUpdateGuardTests {
    private final class Host: AgentUpdateGuardHost {
        struct State {
            var service = AgentUpdateJudge.Service()
            var controlPlane = AgentUpdateGuard.ControlPlane.answers
            var asked: [AgentControlPlaneAccess] = []
            var restarts: [String] = []
            var failedRestarts = 0
            var removals: [String] = []
        }
        let state = Mutex(State())

        func service(_ unit: String) async -> AgentUpdateJudge.Service { state.withLock { $0.service } }

        func ask(_ controlPlane: AgentControlPlaneAccess) async -> AgentUpdateGuard.ControlPlane {
            state.withLock {
                $0.asked.append(controlPlane)
                return $0.controlPlane
            }
        }

        func restart(_ unit: String) async throws {
            try state.withLock {
                if $0.failedRestarts > 0 {
                    $0.failedRestarts -= 1
                    throw AgentUpdateError.swapFailed("systemd is busy")
                }
                $0.restarts.append(unit)
            }
        }

        func removeGuard(of unit: String) async throws { state.withLock { $0.removals.append(unit) } }
    }

    private struct Lab {
        static let unit = "strato-agent.service"
        static let controlPlane = AgentControlPlaneAccess(
            httpBase: "https://example.test:8443", agentName: "host-1",
            spiffe: SPIFFEConfig(enabled: true, trustDomain: "example.test"))
        let directory: String
        let host = Host()
        var binary: String { directory + "/strato-agent" }
        var previous: String { binary + ".prev" }
        var records: AgentUpdateRecords { AgentUpdateRecords(vmStoragePath: directory) }
        var service: AgentUpdateGuardService {
            AgentUpdateGuardService(unitDirectory: directory, systemdMarker: directory)
        }

        func trial() throws -> AgentUpdateTrial { try #require(try records.trial()) }

        /// What the agent does that runs from `path`.
        func participant(_ path: String) -> AgentUpdateParticipant {
            AgentUpdateParticipant(
                records: records, service: service, executable: path, logger: Logger(label: "test.participant"))
        }

        /// Runs the guard. `step` is called before each look with the seconds since the start.
        func runGuard(step: @escaping @Sendable (Int) throws -> Void = { _ in }) async throws {
            var updateGuard = AgentUpdateGuard(records: records, host: host, logger: Logger(label: "test.guard"))
            let clock = Mutex(Duration.zero)
            updateGuard.now = { clock.withLock { $0 } }
            updateGuard.sleep = { duration in
                let seconds = clock.withLock {
                    $0 += duration
                    return Int($0.components.seconds)
                }
                guard seconds < 7200 else { throw CancellationError() }
                try step(seconds)
            }
            try await updateGuard.run()
        }
    }

    private func withLab(_ test: (Lab) async throws -> Void) async throws {
        let directory = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let lab = Lab(directory: directory)
        try "new agent".write(toFile: lab.binary, atomically: true, encoding: .utf8)
        try "old agent".write(toFile: lab.previous, atomically: true, encoding: .utf8)
        try lab.records.save(
            AgentUpdateTrial(
                targetVersion: "v2", previousVersion: "v1", artifactSHA256: "AB", assignedAtMs: 1000,
                binaryPath: lab.binary, previousBinaryPath: lab.previous,
                binarySHA256: try FileHashing.sha256Hex(ofFileAt: lab.binary), unit: Lab.unit))
        try lab.records.save(Lab.controlPlane)
        try await test(lab)
    }

    private func expect(_ lab: Lab, runs content: String, sourceLocation: SourceLocation = #_sourceLocation) throws {
        let current = try String(contentsOfFile: lab.binary, encoding: .utf8)
        #expect(current == content, sourceLocation: sourceLocation)
    }

    private func expect(
        _ lab: Lab, _ state: AgentUpdateTrial.State, sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
        let current = try lab.trial().state
        #expect(current == state, sourceLocation: sourceLocation)
    }

    @Test("An agent that can't start is replaced by the previous one, which knows why")
    func cannotStart() async throws {
        try await withLab { lab in
            lab.host.state.withLock { $0.service.detail = "exit status 1" }
            try await lab.runGuard()

            try expect(lab, runs: "old agent")
            let mode = try FileManager.default.attributesOfItem(atPath: lab.binary)[.posixPermissions] as? Int
            #expect(mode == 0o755)
            try expect(lab, .wentBack)
            lab.host.state.withLock {
                #expect($0.restarts == [Lab.unit])
                #expect($0.removals == [Lab.unit])
                #expect($0.asked.isEmpty)
            }
            let previous = lab.participant(lab.binary)
            #expect(!previous.isOnTrial)
            #expect(
                previous.failure
                    == .init(
                        targetVersion: "v2", artifactSHA256: "AB", assignedAtMs: 1000,
                        reason: "went back to v1 because the new version didn't start within 3 minutes (exit status 1)")
            )
        }
    }

    @Test("An agent that can't connect is replaced by the previous one")
    func cannotConnect() async throws {
        try await withLab { lab in
            var new = lab.participant(lab.binary)
            new.recordStart()
            try await lab.runGuard()
            try expect(lab, runs: "old agent")
            #expect(lab.participant(lab.binary).failure?.reason.contains("didn't connect") == true)
            lab.host.state.withLock {
                #expect($0.asked.first == Lab.controlPlane)
            }
        }
    }

    @Test("A long control plane outage leaves the new agent alone")
    func outage() async throws {
        try await withLab { lab in
            lab.host.state.withLock { $0.controlPlane = .silent }
            try await lab.runGuard { second in
                var new = lab.participant(lab.binary)
                if second == 10 { new.recordStart() }
                if second > 7000 {
                    new.recordContact()
                    new.accept()
                }
            }
            try expect(lab, runs: "new agent")
            try expect(lab, .kept)
            #expect(lab.participant(lab.binary).failure == nil)
            lab.host.state.withLock {
                #expect($0.restarts.isEmpty)
                #expect($0.removals == [Lab.unit])
            }
        }
    }

    @Test("Starts during an identity outage do not trigger rollback when the host recovers")
    func identityRecovers() async throws {
        try await withLab { lab in
            lab.host.state.withLock { $0.controlPlane = .noIdentity }
            for _ in 1...5 {
                var new = lab.participant(lab.binary)
                new.recordStart()
            }
            try await lab.runGuard { second in
                var new = lab.participant(lab.binary)
                if second == 10 {
                    lab.host.state.withLock { $0.controlPlane = .answers }
                    new.recordStart()
                    new.recordContact()
                }
                if second == 20 { new.accept() }
            }
            try expect(lab, runs: "new agent")
            try expect(lab, .kept)
            lab.host.state.withLock { #expect($0.restarts.isEmpty) }
        }
    }

    @Test("A guard that starts again after an identity outage still ignores the starts in it")
    func restartAfterIdentityOutage() async throws {
        try await withLab { lab in
            lab.host.state.withLock { $0.controlPlane = .noIdentity }
            for _ in 1...5 {
                var new = lab.participant(lab.binary)
                new.recordStart()
            }
            await #expect(throws: CancellationError.self) {
                try await lab.runGuard { second in if second == 30 { throw CancellationError() } }
            }

            // The reboot that fixes the host also starts the agent once more.
            lab.host.state.withLock { $0.controlPlane = .answers }
            var new = lab.participant(lab.binary)
            new.recordStart()
            try await lab.runGuard { second in
                var new = lab.participant(lab.binary)
                if second == 10 { new.recordContact() }
                if second == 20 { new.accept() }
            }
            try expect(lab, .kept)
            lab.host.state.withLock { #expect($0.restarts.isEmpty) }
        }
    }

    @Test("A guard that starts again during an identity outage still counts the starts before it")
    func restartDuringIdentityOutage() async throws {
        try await withLab { lab in
            for _ in 1...4 {
                var new = lab.participant(lab.binary)
                new.recordStart()
            }
            await #expect(throws: CancellationError.self) {
                try await lab.runGuard { second in if second == 30 { throw CancellationError() } }
            }

            lab.host.state.withLock { $0.controlPlane = .noIdentity }
            try await lab.runGuard { second in
                if second == 30 {
                    lab.host.state.withLock { $0.controlPlane = .answers }
                    var new = lab.participant(lab.binary)
                    new.recordStart()
                }
            }
            #expect(lab.participant(lab.binary).failure?.reason.contains("had to be started 5 times") == true)
        }
    }

    @Test("What the guard of an earlier update judged doesn't count for this one")
    func earlierGuard() async throws {
        try await withLab { lab in
            let trial = try lab.trial()
            let starts = AgentUpdateJudge.JudgedStarts(count: 5, withoutIdentity: [1, 2])
            try lab.records.save(starts, of: trial)
            #expect(try lab.records.judgedStarts(of: trial) == starts)

            let next = AgentUpdateTrial(
                targetVersion: "v3", previousVersion: "v2", artifactSHA256: "CD", assignedAtMs: 2000,
                binaryPath: lab.binary, previousBinaryPath: lab.previous, binarySHA256: "", unit: Lab.unit)
            #expect(try lab.records.judgedStarts(of: next) == nil)
        }
    }

    @Test("An agent that connects and keeps ending is replaced even if the guard has no identity")
    func crashLoopWhileOnlyGuardLacksIdentity() async throws {
        try await withLab { lab in
            lab.host.state.withLock { $0.controlPlane = .noIdentity }
            try await lab.runGuard { second in
                var new = lab.participant(lab.binary)
                if second <= 200 {
                    new.recordStart()
                    new.recordContact()
                }
                if second == 1000 { new.accept() }
            }
            lab.host.state.withLock { #expect(!$0.restarts.isEmpty, "never went back") }
        }
    }

    @Test("Recent contact does not hide an identity outage during subsequent starts")
    func identityLostAfterContact() async throws {
        try await withLab { lab in
            var first = lab.participant(lab.binary)
            first.recordStart()
            first.recordContact()
            try await lab.runGuard { second in
                if second == 10 {
                    lab.host.state.withLock { $0.controlPlane = .noIdentity }
                    for _ in 1...4 {
                        var new = lab.participant(lab.binary)
                        new.recordStart()
                    }
                }
                if second == 30 {
                    lab.host.state.withLock { $0.controlPlane = .answers }
                    var recovered = lab.participant(lab.binary)
                    recovered.recordStart()
                    recovered.accept()
                }
            }
            try expect(lab, .kept)
            lab.host.state.withLock { #expect($0.restarts.isEmpty) }
        }
    }

    @Test("An agent that the control plane refuses is replaced")
    func refused() async throws {
        try await withLab { lab in
            var new = lab.participant(lab.binary)
            new.recordStart()
            new.recordContact()
            #expect(new.isOnTrial)
            new.refuse(reason: "failed its health check: lost tpm")
            #expect(!new.isOnTrial)
            // The first word counts.
            new.accept()
            try await lab.runGuard()
            #expect(
                lab.participant(lab.binary).failure?.reason
                    == "went back to v1 because the new version failed its health check: lost tpm")
        }
    }

    @Test("A guard that was interrupted carries on, and touches the binary only once")
    func interrupted() async throws {
        try await withLab { lab in
            lab.host.state.withLock { $0.failedRestarts = 1 }
            await #expect(throws: AgentUpdateError.self) { try await lab.runGuard() }
            try expect(lab, .goingBack)
            try expect(lab, runs: "old agent")
            // Somebody installs another version before the guard is back.
            try "third agent".write(toFile: lab.binary, atomically: true, encoding: .utf8)
            try await lab.runGuard()
            try expect(lab, runs: "third agent")
            try expect(lab, .wentBack)
            lab.host.state.withLock { #expect($0.restarts == [Lab.unit]) }
        }
    }

    @Test("A guard whose update is decided only removes itself")
    func alreadyDecided() async throws {
        try await withLab { lab in
            var trial = try lab.trial()
            trial.state = .kept
            try lab.records.save(trial)
            try await lab.runGuard()
            try expect(lab, runs: "new agent")
            lab.host.state.withLock {
                #expect($0.restarts.isEmpty)
                #expect($0.removals == [Lab.unit])
            }
        }
    }

    @Test("What an earlier update left behind doesn't count for this one")
    func earlierProgress() async throws {
        try await withLab { lab in
            var other = AgentUpdateProgress(trialID: UUID())
            other.accepted = true
            try lab.records.save(other)
            let progress = try lab.records.progress(of: lab.trial())
            #expect(progress == nil)
            try await lab.runGuard()
            try expect(lab, runs: "old agent")
        }
    }

    @Test("A verdict that couldn't be saved counts once the control plane repeats it")
    func verdictNotSaved() async throws {
        try await withLab { lab in
            var new = lab.participant(lab.binary)
            new.recordStart()
            // A directory in the place of the record keeps it from being replaced.
            let record = lab.records.directory + "/progress.json"
            try FileManager.default.removeItem(atPath: record)
            try FileManager.default.createDirectory(atPath: record + "/in-the-way", withIntermediateDirectories: true)
            new.accept()
            #expect(new.isOnTrial)
            new.refuse(reason: "is worse")
            #expect(new.isOnTrial)

            try FileManager.default.removeItem(atPath: record)
            new.recordContact()
            var saved = try lab.records.progress(of: lab.trial())
            #expect(saved?.starts == 1 && saved?.contacts == 1)
            #expect(saved?.accepted == nil && saved?.reason == nil)
            new.accept()
            #expect(!new.isOnTrial)
            saved = try lab.records.progress(of: lab.trial())
            #expect(saved?.accepted == true)
        }
    }

    @Test("Another update waits while the guard still needs the previous binary")
    func nextUpdateWaits() async throws {
        try await withLab { lab in
            let new = lab.participant(lab.binary)
            #expect(new.reasonToWait() == nil)
            try "".write(toFile: lab.service.path(for: Lab.unit), atomically: true, encoding: .utf8)
            #expect(new.reasonToWait() == "the update to v2 is still being checked")
            var trial = try lab.trial()
            trial.state = .kept
            try lab.records.save(trial)
            #expect(new.reasonToWait() == nil)
        }
    }

    @Test("A record from a later version can still be read")
    func laterRecord() throws {
        let trial = try JSONDecoder().decode(
            AgentUpdateTrial.self,
            from: Data(
                #"""
                {"schemaVersion":2,"id":"8E1B7F0C-3C55-4F0E-9E43-1A2B3C4D5E6F","targetVersion":"v3",
                "previousVersion":"v2","artifactSHA256":"ab","binaryPath":"/a","previousBinaryPath":"/a.prev",
                "binarySHA256":"cd","unit":"strato-agent.service","state":"paused","color":"red"}
                """#.utf8))
        #expect(trial.state == .kept)
        #expect(trial.assignedAtMs == nil)
        #expect(trial.failure == nil)
    }

    @Test("Without an update there is nothing to report and nothing to wait for")
    func noUpdate() throws {
        let directory = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        var participant = AgentUpdateParticipant(vmStoragePath: directory, logger: Logger(label: "test.participant"))
        participant.recordStart()
        participant.recordContact()
        participant.accept()
        #expect(participant.failure == nil)
        #expect(participant.reasonToWait() == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory).isEmpty)
    }
}
