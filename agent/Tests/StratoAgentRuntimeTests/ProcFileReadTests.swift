#if os(Linux)
import Foundation
import Testing

@testable import StratoAgentRuntime

/// Swift 6.4.0 to 6.4.3 misread files over 4 KB that report a size of 0, as all
/// of `/proc` does: the contents were wrong, or the process died (#2231). The
/// agent relies on a toolchain that reads them whole.
@Suite("Reading /proc")
struct ProcFileReadTests {
    @Test("A /proc file over 4 KB is read whole")
    func longFile() throws {
        // The command line of a process is a long file with known contents.
        let argument = String((0..<30_000).map { Character(Unicode.Scalar(UInt8(97 + $0 % 23))) })
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "echo ready; read line", "sh", argument]
        let input = Pipe()
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        defer {
            try? input.fileHandleForWriting.close()
            process.waitUntilExit()
        }

        // The new process has the command line of this one until it runs `sh`.
        #expect(output.fileHandleForReading.availableData == Data("ready\n".utf8))

        let path = "/proc/\(process.processIdentifier)/cmdline"
        let expected = ["/bin/sh", "-c", "echo ready; read line", "sh", argument].map { $0 + "\0" }.joined()
        #expect(try String(contentsOfFile: path, encoding: .utf8) == expected)
        #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == Data(expected.utf8))
    }

    @Test("The host's boot time is known")
    func bootTime() throws {
        #expect(HostInfoProbe.gather().bootTime.seconds > 0)
    }
}
#endif
