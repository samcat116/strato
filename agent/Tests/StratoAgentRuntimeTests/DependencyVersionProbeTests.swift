import Testing

@testable import StratoAgentRuntime

@Suite("Installed versions of the host's software")
struct DependencyVersionProbeTests {
    @Test(
        "The version is found in what each program prints",
        arguments: [
            ("CoreDNS-1.12.0\nlinux/amd64, go1.23.3, 51e11f1\n", "1.12.0"),
            ("alloy, version v1.17.1 (branch: HEAD, revision: 1a2b3c)\n  go version: go1.25.1\n", "1.17.1"),
            ("ovn-controller 26.03.0\nOpen vSwitch Library 3.7.0\n", "26.03.0"),
            ("zebra version 10.5.1\n", "10.5.1"),
        ])
    func parse(output: String, version: String) {
        #expect(DependencyVersionProbe.parse(output) == version)
    }
}
