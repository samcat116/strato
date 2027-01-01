#if os(Linux)
import Foundation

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
