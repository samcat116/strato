import Foundation
import Logging
import StratoAgentTestSupport
import Synchronization
import Testing

@testable import StratoAgentCore

@Suite("Update guard as a systemd service")
struct AgentUpdateGuardServiceTests {
    private static let unit = "strato-agent.service"
    private static let guardUnit = "strato-agent-update-guard.service"
    private static let controlPlane = AgentControlPlaneAccess(
        httpBase: "https://example.test", agentName: "host-1", spiffe: nil)

    /// Answers `systemctl`, and calls `onCall` before.
    private struct Systemctl: NodeDependencyCommandExecuting {
        var output = ""
        var failing: String?
        var onCall: @Sendable ([String]) -> Void = { _ in }

        func execute(_ command: BoundedHostCommand) async throws -> ProcessResult {
            onCall(command.arguments)
            let failed = failing.map(command.arguments.contains) ?? false
            return ProcessResult(
                terminationStatus: failed ? 1 : 0, standardOutput: Data(output.utf8),
                standardError: Data(failed ? "Unit not found".utf8 : "".utf8))
        }
    }

    @Test(
        "The agent's own unit is read from its cgroup",
        arguments: [
            ("0::/system.slice/strato-agent.service\n", "strato-agent.service"),
            ("0::/system.slice/system-strato.slice/strato@a.service/payload\n", "strato@a.service"),
            ("1:name=systemd:/system.slice/strato-agent.service\n", "strato-agent.service"),
            ("0::/user.slice/user-0.slice/session-1.scope\n", nil), ("0::/\n", nil), ("", nil),
        ] as [(String, String?)])
    func cgroup(text: String, unit: String?) {
        #expect(AgentUpdateGuardService.unit(inCgroup: text) == unit)
    }

    @Test("Only the process that systemd starts again counts as the agent's service")
    func ownUnit() async throws {
        let cgroup = "0::/system.slice/strato-agent.service\n"
        var service = AgentUpdateGuardService(executor: Systemctl(output: "MainPID=42\n"), systemdMarker: "/")
        #expect(await service.unitOfThisProcess(cgroup: cgroup, pid: 42) == Self.unit)
        #expect(await service.unitOfThisProcess(cgroup: cgroup, pid: 43) == nil)
        service.systemdMarker = "/nonexistent"
        #expect(await service.unitOfThisProcess(cgroup: cgroup, pid: 42) == nil)
    }

    @Test("The guard runs from the previous binary, and systemd doesn't expand its paths")
    func unitFile() throws {
        let text = try AgentUpdateGuardService.unitFile(
            guardBinary: "/opt/my \"agent\"/100%/$x/strato-agent.prev", directory: "/var/lib/strato/.agent-update")
        #expect(
            text.contains(
                #"ExecStart="/opt/my \"agent\"/100%%/$$x/strato-agent.prev" update-guard "#
                    + #"--directory "/var/lib/strato/.agent-update""# + "\n"))
        #expect(throws: AgentUpdateError.self) {
            try AgentUpdateGuardService.unitFile(guardBinary: "/opt/a\nExecStartPre=/bin/x", directory: "/var")
        }
        #expect(throws: AgentUpdateError.self) {
            try AgentUpdateGuardService.unitFile(guardBinary: "agent.prev", directory: "/var")
        }
    }

    @Test("What systemd says about the agent")
    func serviceState() {
        func state(_ properties: [String: String]) -> AgentUpdateJudge.Service {
            AgentUpdateGuardService.service(properties)
        }
        #expect(
            state(["ActiveState": "active", "ExecMainStatus": "0", "ExecMainCode": "0", "NRestarts": "0"]) == .init())
        #expect(
            state(["ActiveState": "activating", "ExecMainStatus": "64", "ExecMainCode": "1", "NRestarts": "7"])
                == .init(detail: "exit status 64, started 7 times"))
        #expect(
            state(["ActiveState": "failed", "ExecMainStatus": "11", "ExecMainCode": "3", "NRestarts": "0"])
                == .init(detail: "ended by signal 11"))
        #expect(state(["ActiveState": "inactive", "ExecMainStatus": "0"]).isStopped)
        #expect(!state([:]).isStopped)
    }

    // MARK: - With the updater

    private struct Host {
        let directory: String
        var binary: String { directory + "/strato-agent" }
        var guardFile: String { directory + "/" + AgentUpdateGuardServiceTests.guardUnit }
        var records: AgentUpdateRecords { AgentUpdateRecords(vmStoragePath: directory) }
        func files() throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: directory).filter { $0 != "artifact" }.sorted()
        }
    }

    private func withHost(_ test: (Host) async throws -> Void) async throws {
        let directory = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        try "old agent".write(toFile: directory + "/strato-agent", atomically: true, encoding: .utf8)
        try await test(Host(directory: directory))
    }

    private func update(_ host: Host, contract: String, systemctl: Systemctl) async throws {
        let artifact = host.directory + "/artifact"
        try "#!/bin/sh\n[ \"$1\" != update-contract ] || echo '\(contract)'\n"
            .write(toFile: artifact, atomically: true, encoding: .utf8)
        let updater = AgentUpdater(
            logger: Logger(label: "test.agent-updater"), installMode: .supervisedBinary, binaryPath: host.binary,
            download: { _, destination in try FileManager.default.copyItem(atPath: artifact, toPath: destination) },
            rollback: AgentUpdateRollback(
                targetVersion: "v2", previousVersion: "v1", assignedAtMs: 1000,
                controlPlane: Self.controlPlane, unit: Self.unit,
                records: host.records,
                service: AgentUpdateGuardService(executor: systemctl, unitDirectory: host.directory)))
        _ = try await updater.applyUpdate(
            artifactURL: "https://example.test/strato-agent", sha256: try AgentUpdater.sha256Hex(ofFileAt: artifact),
            artifactKind: .binary, tarballMember: nil)
    }

    @Test("The guard runs before the new agent is in place")
    func guardFirst() async throws {
        try await withHost { host in
            let calls = Mutex([(arguments: [String], binary: String?)]())
            let binary = host.binary
            try await update(
                host, contract: #"{"recordsProgress":true}"#,
                systemctl: Systemctl { arguments in
                    let content = try? String(contentsOfFile: binary, encoding: .utf8)
                    calls.withLock { $0.append((arguments, content)) }
                })
            calls.withLock {
                #expect(
                    $0.map(\.arguments) == [
                        ["daemon-reload"], ["enable", Self.guardUnit], ["restart", Self.guardUnit],
                    ])
                #expect($0.allSatisfy { $0.binary == "old agent" })
            }
            let trial = try #require(try host.records.trial())
            #expect(trial.state == .pending)
            let installed = try FileHashing.sha256Hex(ofFileAt: host.binary)
            #expect(trial.binarySHA256 == installed)
            #expect(trial.previousBinaryPath == host.binary + ".prev")
            let controlPlane = try host.records.controlPlane()
            #expect(controlPlane == Self.controlPlane)
            #expect(trial.assignedAtMs == 1000)
            let unitFile = try String(contentsOfFile: host.guardFile, encoding: .utf8)
            #expect(unitFile.contains("strato-agent.prev\" update-guard --directory "))
        }
    }

    @Test("Without its guard the update doesn't happen, and nothing is left behind")
    func guardDoesNotStart() async throws {
        try await withHost { host in
            let error = await #expect(throws: AgentUpdateError.self) {
                try await update(
                    host, contract: #"{"recordsProgress":true}"#, systemctl: Systemctl(failing: "restart"))
            }
            #expect(error?.description.contains("Unit not found") == true)
            #expect(try String(contentsOfFile: host.binary, encoding: .utf8) == "old agent")
            #expect(try host.files() == [".agent-update", "strato-agent"])
            let trial = try host.records.trial()
            #expect(trial?.state == .kept)
        }
    }

    @Test("A version that wouldn't tell the guard how it is doing is installed without one")
    func olderVersion() async throws {
        try await withHost { host in
            try await update(host, contract: #"{"checksHost":true}"#, systemctl: Systemctl(failing: "restart"))
            #expect(try String(contentsOfFile: host.binary, encoding: .utf8).hasPrefix("#!/bin/sh"))
            #expect(try host.files() == ["strato-agent", "strato-agent.prev"])
        }
    }
}
