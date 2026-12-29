import Foundation
import StratoAgentCore
import Testing

#if os(Linux)
import Glibc
#else
import Darwin
#endif

@testable import StratoAgentRuntime

@Suite("Daemon version probes")
struct DependencyDaemonVersionProbeTests {
    private struct Stub: NodeDependencyCommandExecuting {
        let expected: [String]
        let text: String
        var status: Int32 = 0

        func execute(_ command: BoundedHostCommand) async throws -> ProcessResult {
            #expect(command.arguments == expected)
            #expect(command.executable.hasPrefix("/"))
            #expect(command.timeout == .seconds(3))
            #expect(command.outputLimitBytes == 16 * 1024)
            return .init(terminationStatus: status, standardOutput: Data(text.utf8), standardError: Data())
        }
    }

    @Test("Appctl queries the running daemon rather than its own version")
    func appctl() async {
        let ovs = await DependencyDaemonVersionProbe.appctlVersion(
            .ovs,
            executor: Stub(expected: ["-t", "ovs-vswitchd", "version"], text: "ovs-vswitchd (Open vSwitch) 3.6.1\n"),
            isExecutable: { _ in true })
        let ovn = await DependencyDaemonVersionProbe.appctlVersion(
            .ovn,
            executor: Stub(
                expected: ["-t", "ovn-controller", "version"],
                text: "ovn-controller 26.03.1\nOpen vSwitch Library 3.6.1\n"),
            isExecutable: { _ in true })
        #expect(ovs == "3.6.1")
        #expect(ovn == "26.03.1")
    }

    @Test("Failed commands and library-only versions are not daemon evidence")
    func unknown() async {
        for (text, status) in [("Open vSwitch Library 3.6.1\n", Int32(0)), ("ovn-controller 26.03.1", Int32(1))] {
            #expect(
                await DependencyDaemonVersionProbe.appctlVersion(
                    .ovn, executor: Stub(expected: ["-t", "ovn-controller", "version"], text: text, status: status),
                    isExecutable: { _ in true }) == nil)
        }
    }

    @Test("Systemd MainPID rejects missing or nonpositive process IDs")
    func pid() async {
        for text in ["0", "1", "-7", "12 root", ""] {
            #expect(
                await DependencyDaemonVersionProbe.mainPID(
                    unit: "strato-alloy.service",
                    executor: Stub(
                        expected: ["show", "strato-alloy.service", "--property=MainPID", "--value"], text: text))
                    == nil)
        }
        #expect(
            await DependencyDaemonVersionProbe.mainPID(
                unit: "strato-alloy.service",
                executor: Stub(
                    expected: ["show", "strato-alloy.service", "--property=MainPID", "--value"], text: "123\n"))
                == 123)
    }

    @Test("Only an exact trusted executable image is eligible, even with a reused PID")
    func trust() {
        let expected = "/usr/local/lib/strato/alloy"
        let executable = mode_t(S_IFREG) | 0o755
        func trust(_ target: String, uid: uid_t = 0, mode: mode_t = executable, directories: Bool = true) -> String? {
            DependencyDaemonVersionProbe.trustedImagePath(
                target: target, candidates: [expected], uid: uid, mode: mode,
                directoryIsTrusted: { _ in directories })
        }
        #expect(trust(expected) == expected)
        #expect(trust(expected + " (deleted)") == expected)
        #expect(trust("/tmp/alloy") == nil)
        #expect(trust(expected + ".evil") == nil)
        #expect(trust(expected, uid: 1000) == nil)
        #expect(trust(expected, mode: mode_t(S_IFREG) | 0o775) == nil)
        #expect(trust(expected, mode: mode_t(S_IFREG) | 0o6755) == nil)
        #expect(trust(expected, mode: mode_t(S_IFDIR) | 0o755) == nil)
        #expect(trust(expected, directories: false) == nil)
    }
}
