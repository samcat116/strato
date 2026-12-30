import Foundation
import Logging
import StratoAgentTestSupport
import StratoShared
import Testing

@testable import StratoAgentCore

/// The staged agent is a shell script here, run by the real subprocess runner.
@Suite("Host check before an agent update")
struct AgentUpdaterHostCheckTests {
    private static let tooOld = #"{"id":"ovs/version","message":"Open vSwitch 3.5.1 is too old: Strato needs 3.7"}"#

    private struct Host {
        let directory: String
        var binary: String { directory + "/strato-agent" }
        var previous: String { binary + ".prev" }
        func current() throws -> String { try String(contentsOfFile: binary, encoding: .utf8) }
        func calls() -> [String] {
            (try? String(contentsOfFile: directory + "/calls", encoding: .utf8))?
                .split(separator: "\n").map(String.init) ?? []
        }
    }

    private func withHost(_ test: (Host) async throws -> Void) async throws {
        let directory = try makeTempDir()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let host = Host(directory: directory)
        try "old agent".write(toFile: host.binary, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: host.binary)
        try await test(host)
    }

    /// - Parameters:
    ///   - contract: What `update-contract` does.
    ///   - check: What `check-host` does. `$n` counts its calls.
    ///   - setup: What `host setup` does. The control plane doesn't allow it if nil.
    ///   - maySetUpHost: Whether it still allows it after the download.
    private func update(
        _ host: Host, contract: String = #"echo '{"checksHost":true}'"#, check: String,
        currentProblems: [HostRequirementReport.Problem] = [], setup: String? = nil,
        maySetUpHost: Bool = true
    ) async throws {
        let (updater, sha256) = try stage(
            host, contract: contract, check: check, currentProblems: currentProblems, setup: setup,
            maySetUpHost: maySetUpHost)
        _ = try await updater.applyUpdate(
            artifactURL: "https://example.test/strato-agent", sha256: sha256, artifactKind: .binary,
            tarballMember: nil)
    }

    private func stage(
        _ host: Host, contract: String, check: String, currentProblems: [HostRequirementReport.Problem],
        setup: String?, maySetUpHost: Bool = true
    ) throws -> (AgentUpdater, sha256: String) {
        let staged = """
            #!/bin/sh
            echo "$*" >> '\(host.directory)/calls'
            n=$(grep -c '^check-host' '\(host.directory)/calls')
            case "$1" in
            --version) echo 'strato-agent new' ;;
            update-contract) \(contract) ;;
            check-host) \(check) ;;
            host) \(setup ?? "exit 1") ;;
            esac
            """
        let artifact = host.directory + "/artifact"
        try staged.write(toFile: artifact, atomically: true, encoding: .utf8)
        var willSetUpHost: (@Sendable () async -> Bool)?
        if setup != nil {
            willSetUpHost = {
                FileManager.default.createFile(atPath: host.directory + "/told", contents: nil) && maySetUpHost
            }
        }
        var updater = AgentUpdater(
            logger: Logger(label: "test.agent-updater"), installMode: .supervisedBinary, binaryPath: host.binary,
            download: { _, destination in try FileManager.default.copyItem(atPath: artifact, toPath: destination) },
            hostCheck: AgentUpdateHostCheck(options: ["--config-file", "/etc/strato/config.toml"]) {
                HostRequirementReport(problems: currentProblems)
            },
            willSetUpHost: willSetUpHost)
        updater.hostCheckRetryDelay = .zero
        return (updater, try AgentUpdater.sha256Hex(ofFileAt: artifact))
    }

    @Test("A host with too old an Open vSwitch keeps its agent, and the reason says so")
    func hostNotReady() async throws {
        try await withHost { host in
            let error = await #expect(throws: AgentUpdateError.self) {
                try await update(host, check: "echo '{\"schemaVersion\":1,\"problems\":[\(Self.tooOld)]}'")
            }
            let reason = try #require(error).description
            #expect(reason.hasSuffix("Open vSwitch 3.5.1 is too old: Strato needs 3.7"))
            #expect(try host.current() == "old agent")
            #expect(!FileManager.default.fileExists(atPath: host.previous))
            let check = "check-host --config-file /etc/strato/config.toml"
            #expect(host.calls() == ["--version", "update-contract", check, check])
            let files = try FileManager.default.contentsOfDirectory(atPath: host.directory)
            #expect(!files.contains { $0.hasPrefix(".strato-agent-update-") })
        }
    }

    @Test("A host that is ready gets the new agent")
    func hostReady() async throws {
        try await withHost { host in
            try await update(host, check: "echo '{\"schemaVersion\":1,\"problems\":[]}'")
            #expect(try host.current().hasPrefix("#!/bin/sh"))
            #expect(try String(contentsOfFile: host.previous, encoding: .utf8) == "old agent")
        }
    }

    @Test("What the running agent misses too doesn't hold the update back")
    func knownProblem() async throws {
        try await withHost { host in
            try await update(
                host, check: "echo '{\"schemaVersion\":1,\"problems\":[\(Self.tooOld)]}'",
                currentProblems: [.init(id: "ovs/version", message: "Open vSwitch is too old")])
            #expect(try host.current().hasPrefix("#!/bin/sh"))
        }
    }

    @Test("A service that is just restarting doesn't stop the update")
    func passingProblem() async throws {
        try await withHost { host in
            try await update(
                host,
                check: """
                    if [ "$n" -gt 1 ]; then echo '{"schemaVersion":1,"problems":[]}'
                    else echo '{"schemaVersion":1,"problems":[\(Self.tooOld)]}'; fi
                    """)
            #expect(try host.current().hasPrefix("#!/bin/sh"))
        }
    }

    @Test("An agent from before the check can still be installed")
    func olderAgent() async throws {
        try await withHost { host in
            try await update(host, contract: "exit 64", check: "exit 1")
            #expect(try host.current().hasPrefix("#!/bin/sh"))
            #expect(host.calls() == ["--version", "update-contract"])
        }
    }

    @Test("An agent that can't check the host doesn't replace the old one", arguments: ["exit 1", "echo nonsense"])
    func brokenCheck(answer: String) async throws {
        try await withHost { host in
            await #expect(throws: AgentUpdateError.self) { try await update(host, check: answer) }
            await #expect(throws: AgentUpdateError.self) { try await update(host, contract: answer, check: "") }
            let current = try host.current()
            #expect(current == "old agent")
        }
    }

    private static let setsUpHost = #"echo '{"checksHost":true,"setsUpHost":true}'"#
    private static let ready = "echo '{\"schemaVersion\":1,\"problems\":[]}'"

    @Test("A host stays as it is when the permission went during the download, and the agent is updated all the same")
    func permissionWithdrawn() async throws {
        try await withHost { host in
            try await update(
                host, contract: Self.setsUpHost, check: Self.ready, setup: "exit 1", maySetUpHost: false)
            #expect(!host.calls().contains { $0.hasPrefix("host setup") })
            #expect(try host.current().hasPrefix("#!/bin/sh"))
        }
    }

    @Test("The new agent sets the host up before it checks it, and only when it may and can")
    func setsUpHost() async throws {
        let check = "check-host --config-file /etc/strato/config.toml"
        let setup =
            #"echo progress >&2; echo '{"done":[{"id":"coredns","summary":"Update CoreDNS.","needsOperator":false}]}'"#
        for (contract, setup, isDone) in [
            (Self.setsUpHost, setup, true), (Self.setsUpHost, nil, false),
            (#"echo '{"checksHost":true}'"#, setup, false),
        ] {
            try await withHost { host in
                try await update(host, contract: contract, check: Self.ready, setup: setup)
                let setupCall = isDone ? ["host setup --automatic --json"] : []
                #expect(host.calls() == ["--version", "update-contract"] + setupCall + [check])
                #expect(FileManager.default.fileExists(atPath: host.directory + "/told") == isDone)
                #expect(try host.current().hasPrefix("#!/bin/sh"))
            }
        }
    }

    @Test("A host that can't be set up keeps its agent, and the reason is the setup's own")
    func setupFails() async throws {
        for (setup, reason) in [
            (#"echo '{"done":[],"error":"strato-alloy.service is down"}' | cat; exit 1"#, "strato-alloy.service"),
            ("echo broken >&2; exit 3", "host setup exited 3: broken"),
        ] {
            try await withHost { host in
                let error = await #expect(throws: AgentUpdateError.self) {
                    try await update(host, contract: Self.setsUpHost, check: Self.ready, setup: setup)
                }
                let failure = try #require(error).description
                #expect(failure.contains(reason))
                #expect(try host.current() == "old agent")
            }
        }
    }

    // MARK: - Preview

    private func preview(
        _ host: Host, contract: String = setsUpHost, check: String = ready, setup: String = "exit 1"
    ) async throws -> (hostSetup: HostSetupReport?, obstacles: [AgentUpdateObstacle]) {
        let (updater, sha256) = try stage(host, contract: contract, check: check, currentProblems: [], setup: setup)
        return try await updater.preview(
            artifactURL: "https://example.test/strato-agent", sha256: sha256, artifactKind: .binary,
            tarballMember: nil)
    }

    @Test("A preview says what the new agent would change and miss, and leaves nothing behind")
    func previews() async throws {
        let missing = #"{"id":"coredns/coredns","message":"coredns is not installed (CoreDNS)"}"#
        let setup =
            #"echo '{"done":[],"host":{"mode":"managed","changes":[{"id":"coredns","summary":"Install CoreDNS.","needsOperator":false,"clears":["coredns/coredns"]}]}}'"#
        try await withHost { host in
            let result = try await preview(
                host, check: "echo '{\"schemaVersion\":1,\"problems\":[\(missing),\(Self.tooOld)]}'", setup: setup)
            #expect(
                result.hostSetup?.changes == [
                    HostSetupChange(id: "coredns", summary: "Install CoreDNS.", clears: ["coredns/coredns"])
                ])
            #expect(
                result.obstacles == [
                    AgentUpdateObstacle(summary: "coredns is not installed (CoreDNS)", changeId: "coredns"),
                    AgentUpdateObstacle(summary: "Open vSwitch 3.5.1 is too old: Strato needs 3.7"),
                ])
            #expect(host.calls().contains("host setup --dry-run --json"))
            #expect(!host.calls().contains { $0.contains("--automatic") })
            #expect(try host.current() == "old agent")
            #expect(
                try FileManager.default.contentsOfDirectory(atPath: host.directory).sorted()
                    == ["artifact", "calls", "strato-agent"])
        }
    }

    @Test("Choices that can't be read stop an update that sets the host up, but not a preview")
    func unreadableChoices() async throws {
        let unreadable = #"echo '{"done":[],"error":"mode is unknown"}'; exit 1"#
        for (setup, canChange, expected) in [
            (
                unreadable, true,
                [
                    AgentUpdateObstacle(
                        summary: "Strato can't set this host up: mode is unknown", stopsHostSetup: true)
                ]
            ),
            // No update of this agent changes the host.
            (unreadable, false, []),
            // A host that the installer didn't set up is passed over.
            (#"case "$*" in *--automatic*) echo '{"done":[]}';; *) \#(unreadable);; esac"#, true, []),
        ] as [(String, Bool, [AgentUpdateObstacle])] {
            try await withHost { host in
                var (updater, sha256) = try stage(
                    host, contract: Self.setsUpHost, check: Self.ready, currentProblems: [], setup: setup)
                updater.canChangeThisHost = canChange
                let result = try await updater.preview(
                    artifactURL: "https://example.test/strato-agent", sha256: sha256, artifactKind: .binary,
                    tarballMember: nil)
                #expect(result.hostSetup?.problem == "mode is unknown")
                #expect(result.obstacles == expected)
            }
        }
    }

    @Test("An agent that can't write beside its binary can still look, but not update")
    func directoryNotWritable() async throws {
        try await withHost { host in
            var (updater, sha256) = try stage(
                host, contract: Self.setsUpHost, check: Self.ready, currentProblems: [],
                setup: #"echo '{"done":[],"host":{"mode":"managed","changes":[]}}'"#)
            updater.isWritableDirectory = { _ in false }
            let url = "https://example.test/strato-agent"
            let result = try await updater.preview(
                artifactURL: url, sha256: sha256, artifactKind: .binary, tarballMember: nil)
            #expect(result.hostSetup?.changes == [])
            await #expect(throws: AgentUpdateError.self) {
                try await updater.applyUpdate(
                    artifactURL: url, sha256: sha256, artifactKind: .binary, tarballMember: nil)
            }
            #expect(try host.current() == "old agent")
        }
    }

    @Test("A preview still says what is missing on a host that can't be compared, and of an older version")
    func previewsWithoutPlan() async throws {
        try await withHost { host in
            let result = try await preview(host, setup: #"echo '{"done":[],"error":"No installer"}'; exit 1"#)
            #expect(result.hostSetup?.problem == "No installer")
        }
        try await withHost { host in
            let result = try await preview(host, contract: "exit 64")
            #expect(result.hostSetup == nil && result.obstacles.isEmpty)
            #expect(host.calls() == ["--version", "update-contract"])
        }
        try await withHost { host in
            await #expect(throws: AgentUpdateError.self) { try await preview(host, setup: "echo broken; exit 3") }
        }
    }
}
