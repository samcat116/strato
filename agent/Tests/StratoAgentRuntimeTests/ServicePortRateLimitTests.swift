#if os(Linux)
import Foundation
import Logging
import StratoAgentCore
import Testing

@testable import StratoAgentRuntime

/// Setting the rate limit of a service port, with a stand-in for `tc` that
/// keeps each device's ingress discipline as a file.
@Suite("Service port rate limit")
struct ServicePortRateLimitTests {
    private final class FakeTC {
        let directory: URL
        var path: String { directory.appendingPathComponent("tc").path }

        /// `failures` is how many times Open vSwitch deletes the discipline just
        /// before the filter is added to it, as it did on cloudy (STR-581).
        init(failures: Int = 0) throws {
            directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("fake-tc-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data(String(failures).utf8).write(to: directory.appendingPathComponent("failures"))
            let script = """
                #!/bin/sh
                cd '\(directory.path)' || exit 9
                echo "$*" >> log
                case "$*" in
                "-j qdisc show")
                    separator='['
                    for file in *.ingress; do
                        [ -e "$file" ] || continue
                        printf '%s{"kind":"ingress","dev":"%s"}' "$separator" "${file%.ingress}"
                        separator=','
                    done
                    [ "$separator" = '[' ] && printf '['
                    echo ']' ;;
                "qdisc add"*)
                    [ -e "$4.ingress" ] && { echo "Error: Exclusivity flag on, cannot modify." >&2; exit 2; }
                    touch "$4.ingress" ;;
                "filter replace"*)
                    [ -e refuse ] && { echo "Error: Specified filter kind not found." >&2; exit 2; }
                    left=$(cat failures)
                    if [ "$left" -gt 0 ]; then echo $((left - 1)) > failures; rm -f "$4.ingress"; fi
                    [ -e "$4.ingress" ] || { echo "Error: Parent Qdisc doesn't exists." >&2; exit 2; }
                    touch "$4.filter" ;;
                esac
                """
            try Data(script.utf8).write(to: URL(fileURLWithPath: path))
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
        }

        deinit { try? FileManager.default.removeItem(at: directory) }

        func has(_ file: String) -> Bool {
            FileManager.default.fileExists(atPath: directory.appendingPathComponent(file).path)
        }
        func log() throws -> [String] {
            try String(contentsOf: directory.appendingPathComponent("log"), encoding: .utf8)
                .split(separator: "\n").map(String.init)
        }
    }

    private func service(_ tc: FakeTC, ratePPS: Int = 1024) -> NetworkServiceLinux {
        NetworkServiceLinux(
            tcBinaryPath: tc.path, linkLocalServiceRatePPS: ratePPS, logger: Logger(label: "test"))
    }

    @Test("A discipline that Open vSwitch deletes during setup is added again")
    func retriesLostDiscipline() async throws {
        let tc = try FakeTC(failures: 1)
        await service(tc).apply(
            IngressRateLimit(device: "rsv0", ratePPS: 1024, tcBinaryPath: tc.path), to: "rsv0")
        #expect(tc.has("rsv0.ingress"))
        #expect(tc.has("rsv0.filter"))
    }

    @Test("A limit that can't be set is given up on")
    func givesUp() async throws {
        let tc = try FakeTC(failures: .max)
        await service(tc).apply(
            IngressRateLimit(device: "rsv0", ratePPS: 1024, tcBinaryPath: tc.path), to: "rsv0")
        #expect(!tc.has("rsv0.filter"))
        #expect(try tc.log().count == 2 * NetworkServiceLinux.rateLimitAttempts)
    }

    @Test("Only the ports that lost their limit get it back")
    func restoresLostLimits() async throws {
        let tc = try FakeTC()
        let service = service(tc)
        try Data().write(to: tc.directory.appendingPathComponent("rsv0.ingress"))
        await service.restoreResolverRateLimits(on: ["rsv0", "rsv1"])
        #expect(tc.has("rsv1.filter"))
        #expect(!tc.has("rsv0.filter"), "its limit was still there")

        let before = try tc.log().count
        await service.restoreResolverRateLimits(on: ["rsv0", "rsv1"])
        #expect(try tc.log().dropFirst(before) == ["-j qdisc show"])
    }

    @Test("A port that serves the S3 gateway gets a limit that leaves it out, once")
    func leavesOutGateway() async throws {
        let tc = try FakeTC()
        let service = service(tc)
        try Data().write(to: tc.directory.appendingPathComponent("rsv0.ingress"))
        await service.restoreResolverRateLimits(on: ["rsv0"], gatewayPorts: ["rsv0": 443])
        #expect(try tc.log().contains { $0.contains("dst_port 443") })

        var before = try tc.log().count
        await service.restoreResolverRateLimits(on: ["rsv0"], gatewayPorts: ["rsv0": 443])
        #expect(try tc.log().dropFirst(before) == ["-j qdisc show"])

        before = try tc.log().count
        await service.restoreResolverRateLimits(on: ["rsv0"])
        let after = try tc.log().dropFirst(before)
        #expect(after.contains { $0.hasPrefix("qdisc del") } && !after.contains { $0.contains("443") })
    }

    @Test("A filter that failed is tried again on the next pass, though its discipline is there")
    func retriesFailedFilter() async throws {
        let tc = try FakeTC()
        let service = service(tc)
        let refuse = tc.directory.appendingPathComponent("refuse")
        try Data().write(to: refuse)
        await service.apply(
            IngressRateLimit(device: "rsv0", ratePPS: 1024, tcBinaryPath: tc.path), to: "rsv0")
        #expect(tc.has("rsv0.ingress"))
        #expect(await service.missingRateLimits.keys.sorted() == ["rsv0"])

        // One try a pass while it keeps failing: a discipline and a filter.
        var before = try tc.log().count
        await service.restoreResolverRateLimits(on: ["rsv0"])
        #expect(try tc.log().count == before + 3)
        #expect(!tc.has("rsv0.filter"))

        try FileManager.default.removeItem(at: refuse)
        await service.restoreResolverRateLimits(on: ["rsv0"])
        #expect(tc.has("rsv0.filter"))
        #expect(await service.missingRateLimits.isEmpty)

        before = try tc.log().count
        await service.restoreResolverRateLimits(on: ["rsv0"])
        #expect(try tc.log().dropFirst(before) == ["-j qdisc show"])
    }

    @Test("Without a limit in the configuration, tc isn't run")
    func noLimitConfigured() async throws {
        let tc = try FakeTC()
        await service(tc, ratePPS: 0).restoreResolverRateLimits(on: ["rsv0"])
        #expect(!tc.has("log"))
    }
}
#endif
