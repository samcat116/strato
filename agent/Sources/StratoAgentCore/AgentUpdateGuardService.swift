import Foundation

/// The guard as a systemd service, and the agent's own service next to it.
struct AgentUpdateGuardService: Sendable {
    var executor: any NodeDependencyCommandExecuting = NodeDependencyCommandExecutor()
    var systemctl = SystemdHostAdapter.defaultExecutable
    var unitDirectory = "/etc/systemd/system"
    /// Only there when systemd runs the host.
    var systemdMarker = "/run/systemd/system"

    /// The unit that runs this process, if it is systemd that starts it again.
    func unitOfThisProcess(
        cgroup: String? = try? String(contentsOfFile: "/proc/self/cgroup", encoding: .utf8),
        pid: Int32 = ProcessInfo.processInfo.processIdentifier
    ) async -> String? {
        guard FileManager.default.fileExists(atPath: systemdMarker), let cgroup,
            let unit = Self.unit(inCgroup: cgroup),
            // A process that merely runs in the cgroup, like a shell, isn't started again.
            let properties = try? await show(unit), properties["MainPID"] == String(pid)
        else { return nil }
        return unit
    }

    /// Reads `0::/system.slice/strato-agent.service`.
    static func unit(inCgroup text: String) -> String? {
        for line in text.split(separator: "\n") {
            guard let path = line.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false).last,
                let name = path.split(separator: "/").last(where: { $0.hasSuffix(".service") }), isPlain(name)
            else { continue }
            return String(name)
        }
        return nil
    }

    func name(for unit: String) -> String { String(unit.dropLast(".service".count)) + "-update-guard.service" }

    func path(for unit: String) -> String { "\(unitDirectory)/\(name(for: unit))" }

    func exists(for unit: String) -> Bool { FileManager.default.fileExists(atPath: path(for: unit)) }

    /// Starts the guard, now and after a reboot.
    func start(for trial: AgentUpdateTrial, records directory: String) async throws {
        let text = try Self.unitFile(guardBinary: trial.previousBinaryPath, directory: directory)
        try DurableFileWriter().write(Data(text.utf8), to: path(for: trial.unit), permissions: 0o644)
        try await run(["daemon-reload"])
        try await run(["enable", name(for: trial.unit)])
        // One from an update before this could still be running.
        try await run(["restart", name(for: trial.unit)])
    }

    func stop(for unit: String) async throws {
        guard exists(for: unit) else { return }
        try await run(["disable", "--now", name(for: unit)])
        try FileManager.default.removeItem(atPath: path(for: unit))
        try await run(["daemon-reload"])
    }

    static func unitFile(guardBinary: String, directory: String) throws -> String {
        """
        # Written by strato-agent for one update. It removes this again.
        [Unit]
        Description=Go back to the previous Strato agent if the new one doesn't work
        StartLimitIntervalSec=0

        [Service]
        Type=exec
        ExecStart=\(try quoted(guardBinary)) update-guard --directory \(try quoted(directory))
        Restart=on-failure
        RestartSec=5

        [Install]
        WantedBy=multi-user.target

        """
    }

    private static func quoted(_ path: String) throws -> String {
        guard path.hasPrefix("/"), !path.unicodeScalars.contains(where: { $0.value < 0x20 }) else {
            throw AgentUpdateError.swapFailed("can't name \(path) in a systemd unit")
        }
        let escaped =
            path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "%", with: "%%").replacingOccurrences(of: "$", with: "$$")
        return "\"\(escaped)\""
    }

    private static func isPlain(_ unit: some StringProtocol) -> Bool {
        unit.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "-_.@:\\".contains($0)) } && !unit.hasPrefix("-")
    }

    // MARK: - systemctl

    private func show(_ unit: String) async throws -> [String: String] {
        let output = try await run([
            "show", unit, "--property=MainPID,ActiveState,SubState,ExecMainStatus,ExecMainCode,NRestarts",
        ])
        return Dictionary(
            output.split(separator: "\n").compactMap { line in
                let parts = line.split(separator: "=", maxSplits: 1).map(String.init)
                return parts.count == 2 ? (parts[0], parts[1]) : nil
            }, uniquingKeysWith: { $1 })
    }

    @discardableResult
    private func run(_ arguments: [String]) async throws -> String {
        let result = try await executor.execute(
            BoundedHostCommand(executable: systemctl, arguments: arguments, timeout: .seconds(30)))
        guard result.terminationStatus == 0 else {
            throw AgentUpdateError.swapFailed(
                "systemctl \(arguments.joined(separator: " ")): "
                    + result.combinedOutput.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return String(decoding: result.standardOutput, as: UTF8.self)
    }
}

extension AgentUpdateGuardService {
    func state(of unit: String) async -> AgentUpdateJudge.Service {
        guard let properties = try? await show(unit) else { return .init() }
        return Self.service(properties)
    }

    static func service(_ properties: [String: String]) -> AgentUpdateJudge.Service {
        var details: [String] = []
        if let status = properties["ExecMainStatus"], status != "0" {
            // CLD_EXITED is 1; the others say which signal ended it.
            details.append(properties["ExecMainCode"] == "1" ? "exit status \(status)" : "ended by signal \(status)")
        }
        if let restarts = properties["NRestarts"].flatMap(Int.init), restarts > 1 {
            details.append("started \(restarts) times")
        }
        return .init(
            // One that waits for its next start is "activating".
            isStopped: ["inactive", "deactivating"].contains(properties["ActiveState"]),
            detail: details.isEmpty ? nil : details.joined(separator: ", "))
    }

    func restart(_ unit: String) async throws {
        // A unit that failed too often in a row doesn't start before this. One
        // that didn't fail has nothing to reset, which is no reason to stop here.
        _ = try? await run(["reset-failed", unit])
        try await run(["--no-block", "restart", unit])
    }

    /// Called by the guard itself, so it must not stop the service.
    func removeWithoutStopping(for unit: String) async throws {
        guard exists(for: unit) else { return }
        try await run(["disable", name(for: unit)])
        try FileManager.default.removeItem(atPath: path(for: unit))
        try await run(["daemon-reload"])
    }
}

// MARK: - Before the swap

/// How the running agent makes sure that an update can be undone.
public struct AgentUpdateRollback: Sendable {
    let targetVersion: String
    let previousVersion: String
    let assignedAtMs: Int64?
    let controlPlane: AgentControlPlaneAccess
    let unit: String
    let records: AgentUpdateRecords
    var service = AgentUpdateGuardService()

    /// Nil where nothing but this process could undo an update: without systemd.
    public static func forThisProcess(
        targetVersion: String, previousVersion: String, assignedAtMs: Int64?,
        controlPlane: AgentControlPlaneAccess, vmStoragePath: String
    ) async -> AgentUpdateRollback? {
        guard let unit = await AgentUpdateGuardService().unitOfThisProcess() else { return nil }
        return AgentUpdateRollback(
            targetVersion: targetVersion, previousVersion: previousVersion, assignedAtMs: assignedAtMs,
            controlPlane: controlPlane, unit: unit, records: AgentUpdateRecords(vmStoragePath: vmStoragePath))
    }

    /// Starts the guard for a binary that is about to be put in place.
    func prepare(stagedBinary: String, artifactSHA256: String, binaryPath: String, previousPath: String) async throws {
        let trial = AgentUpdateTrial(
            targetVersion: targetVersion, previousVersion: previousVersion, artifactSHA256: artifactSHA256,
            assignedAtMs: assignedAtMs, binaryPath: binaryPath, previousBinaryPath: previousPath,
            binarySHA256: try FileHashing.sha256Hex(ofFileAt: stagedBinary), unit: unit)
        do {
            try records.save(controlPlane)
            try records.save(trial)
            try await service.start(for: trial, records: records.directory)
        } catch {
            await cancel(trial)
            throw AgentUpdateError.swapFailed("could not prepare the way back to this version: \(error)")
        }
    }

    func cancel() async {
        guard let trial = try? records.trial() else { return }
        await cancel(trial)
    }

    private func cancel(_ trial: AgentUpdateTrial) async {
        try? await service.stop(for: unit)
        var trial = trial
        trial.state = .kept
        try? records.save(trial)
    }
}
