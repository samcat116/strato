#if os(Linux)
import Foundation
import StratoAgentCore
import Testing

/// Installs `script` as the executable `path`.
///
/// Another process writes that file. A test that forks while this one holds it
/// open for writing makes executing it fail with ETXTBSY.
func installScript(_ script: String, at path: String) async throws {
    let source = path + ".source"
    try script.write(toFile: source, atomically: true, encoding: .utf8)
    let install = try await ProcessRunner.run(
        executableURL: URL(fileURLWithPath: "/usr/bin/install"), arguments: ["-m", "755", source, path],
        timeout: .seconds(30))
    try #require(install.terminationStatus == 0, "\(install.combinedOutput)")
}

/// Starts a process with a VMM's exact arguments that serves no API.
func startUnreachableVMM(apiSocket: String, id: String) throws -> Process {
    let vmm = Process()
    vmm.executableURL = URL(fileURLWithPath: "/bin/sh")
    vmm.arguments = ["-c", "while :; do sleep 0.1; done", "firecracker", "--api-sock", apiSocket, "--id", id]
    // One that is left behind must not keep the test run's output open, which
    // whoever reads that output would wait for.
    vmm.standardOutput = FileHandle.nullDevice
    vmm.standardError = FileHandle.nullDevice
    try vmm.run()
    return vmm
}

extension Process {
    /// Ends this process. Not `terminate()`: a child inherits the signal mask
    /// of the thread that started it, which can leave SIGTERM pending for good.
    func killIfRunning() {
        if isRunning { kill(processIdentifier, SIGKILL) }
    }

    /// Waits without blocking a thread, unlike `waitUntilExit()`.
    ///
    /// - Returns: Whether it exited in time.
    func exits(within limit: Duration) async -> Bool {
        let deadline = ContinuousClock.now + limit
        while isRunning, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(10)) }
        return !isRunning
    }
}
#endif
