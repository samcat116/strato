import Foundation
import StratoAgentTestSupport
import StratoShared
import Testing

@testable import StratoAgentCore

@Suite("The Firecracker that a sandbox's snapshot loads in")
struct FirecrackerInstallationsTests {
    /// Puts a stand-in for Firecracker somewhere. Like the real one, it can only
    /// describe a state file that has its own format, which is its content here.
    private func install(_ version: String, format: String, in directory: String, jailer: Bool = true) throws {
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        try installScript(
            """
            #!/bin/sh
            case "$1" in
              --version) echo "Firecracker v\(version)" ;;
              --snapshot-version) echo "v\(format)" ;;
              --describe-snapshot)
                state=$(cat "$2")
                [ "${state%%.*}" = "\(format.prefix { $0 != "." })" ] || exit 1
                echo "v$state" ;;
            esac
            """, at: "\(directory)/firecracker")
        if jailer { try installScript("#!/bin/sh\n", at: "\(directory)/jailer") }
    }

    /// A host with 1.19.0 as its main version, and 1.16.2 and 1.18.0 beside it.
    private func withHost(
        _ body: (_ root: String, _ installations: FirecrackerInstallations, _ state: (String) throws -> String)
            async throws -> Void
    ) async throws {
        let root = try makeTempDir(prefix: "firecrackers")
        defer { try? FileManager.default.removeItem(atPath: root) }
        try install("1.19.0", format: "13.0.0", in: "\(root)/1.19.0")
        try install("1.18.0", format: "12.0.0", in: "\(root)/1.18.0")
        try install("1.16.2", format: "11.0.0", in: "\(root)/1.16.2")
        let installations = FirecrackerInstallations(
            main: FirecrackerInstallation(directory: "\(root)/1.19.0"), directory: root)
        try await body(root, installations) { format in
            try format.write(toFile: "\(root)/state", atomically: true, encoding: .utf8)
            return "\(root)/state"
        }
    }

    @Test(
        "A snapshot loads in the version that took it, or in one with the same state format",
        arguments: [
            ("1.19.0", "13.0.0", "1.19.0"), ("1.16.2", "11.0.0", "1.16.2"), ("v1.16.2", "11.0.0", "1.16.2"),
            // 1.17.0 isn't here, and 1.18.0 has its format.
            ("1.17.0", "12.0.0", "1.18.0"),
            // Nobody wrote the version down.
            (nil, "11.0.0", "1.16.2"), (nil, "13.0.0", "1.19.0"),
        ] as [(String?, String, String)])
    func loads(version: String?, format: String, expected: String) async throws {
        try await withHost { root, installations, state in
            let found = try await installations.loading(snapshotFrom: version, statePath: try state(format))
            #expect(found == FirecrackerInstallation(directory: "\(root)/\(expected)"))
        }
    }

    @Test("A snapshot that no version here can load is refused, with the version that it needs")
    func refuses() async throws {
        try await withHost { _, installations, state in
            // 12.1.0 is newer than what 1.18.0 writes. The last one came from
            // another host, without its version.
            for (version, format) in [("1.20.0", "14.0.0"), ("1.18.3", "12.1.0"), (nil, "14.0.0")] {
                let path = try state(format)
                await #expect {
                    try await installations.loading(snapshotFrom: version, statePath: path)
                } throws: { error in
                    guard case SandboxRuntimeError.snapshotNeedsFirecracker(version, "1.19.0") = error else {
                        return false
                    }
                    // Goes on by itself once someone installs the version.
                    return (error as? SandboxRuntimeError)?.failureClassification == .blocked
                }
            }
        }
    }

    @Test("A Firecracker that can't be asked doesn't count as one that can't load the snapshot")
    func unknown() async throws {
        try await withHost { root, installations, state in
            try installScript("#!/nowhere/sh\n", at: "\(root)/1.16.2/firecracker")
            let path = try state("11.0.0")
            await #expect {
                try await installations.loading(snapshotFrom: nil, statePath: path)
            } throws: { error in
                guard case SandboxRuntimeError.hostCapabilityUnknown = error else { return false }
                return true
            }
        }
    }

    @Test("When the main Firecracker has a name of its own, the others load their snapshots under that name")
    func ownName() async throws {
        try await withHost { root, _, state in
            try install("1.15.0", format: "9.0.0", in: "\(root)/own")
            try FileManager.default.moveItem(atPath: "\(root)/own/firecracker", toPath: "\(root)/own/fc")
            let installations = FirecrackerInstallations(
                main: FirecrackerInstallation(binaryPath: "\(root)/own/fc", jailerPath: "\(root)/own/jailer"),
                directory: root)
            let old = FirecrackerInstallation(
                binaryPath: "\(root)/1.16.2/fc", jailerPath: "\(root)/1.16.2/jailer")
            let path = try state("11.0.0")
            #expect(try await installations.loading(snapshotFrom: "1.16.2", statePath: path) == old)

            // Someone put another build in the folder, so the name follows it.
            try FileManager.default.removeItem(atPath: old.binaryPath)
            try installScript("#!/bin/sh\nexit 1\n", at: old.binaryPath)
            #expect(try await installations.loading(snapshotFrom: "1.16.2", statePath: path) == old)
            #expect(
                try FileManager.default.contentsOfDirectory(atPath: "\(root)/1.16.2").sorted()
                    == ["fc", "firecracker", "jailer"])
            #expect(await installations.installedVersions() == ["1.15.0", "1.19.0", "1.18.0", "1.16.2"])
        }
    }

    @Test("A version without its jailer doesn't count")
    func needsJailer() async throws {
        try await withHost { root, installations, state in
            try FileManager.default.removeItem(atPath: "\(root)/1.16.2/jailer")
            let path = try state("11.0.0")
            await #expect(throws: SandboxRuntimeError.self) {
                try await installations.loading(snapshotFrom: "1.16.2", statePath: path)
            }
        }
    }

    @Test("The host's own Firecracker still loads its snapshots when Strato's is the main one")
    func hostsOwn() async throws {
        try await withHost { root, _, state in
            try install("1.15.0", format: "9.0.0", in: "\(root)/bin")
            let installations = FirecrackerInstallations(
                main: FirecrackerInstallation(directory: "\(root)/1.19.0"), directory: root,
                hostDirectories: ["\(root)/bin"])
            let found = try await installations.loading(snapshotFrom: "1.15.0", statePath: try state("9.0.0"))
            #expect(found == FirecrackerInstallation(directory: "\(root)/bin"))
        }
    }

    @Test("The agent uses the version of its release, and the newest one until that is installed")
    func installedBinary() async throws {
        try await withHost { root, _, _ in
            #expect(
                FirecrackerInstallations.installedBinary(preferring: "1.18.0", in: root) == "\(root)/1.18.0/firecracker"
            )
            #expect(
                FirecrackerInstallations.installedBinary(preferring: "1.20.0", in: root) == "\(root)/1.19.0/firecracker"
            )
            #expect(FirecrackerInstallations.installedBinary(preferring: "1.20.0", in: "\(root)/none") == nil)
        }
    }

    @Test("A host says before a checkpoint whether it could load that again")
    func obstacle() async throws {
        try await withHost { root, installations, _ in
            for version in ["1.19.0", "1.16.2", "1.17.0", "1.99.0"] {
                #expect(await installations.obstacle(toLoadingFrom: version) == nil)
            }
            try FileManager.default.removeItem(atPath: "\(root)/1.16.2")
            guard
                case .snapshotNeedsFirecracker("1.16.2", "1.19.0") =
                    await installations.obstacle(toLoadingFrom: "1.16.2")
            else {
                Issue.record("1.16.2 is gone")
                return
            }
            // A program that doesn't answer may be the right one.
            try installScript("#!/bin/sh\nexit 1\n", at: "\(root)/1.18.0/firecracker")
            #expect(await installations.obstacle(toLoadingFrom: "1.16.2") == nil)
            #expect(await installations.installedVersions() == ["1.19.0", "unknown"])
        }
    }

    @Test("The state format of the version that Strato installs is known")
    func pinnedFormat() throws {
        let version = try #require(HostSoftwareCatalog.firecracker.release?.version)
        #expect(FirecrackerSnapshotFeatures.canLoad(snapshotFrom: "1.16.2", with: [version]) != nil)
    }
}
