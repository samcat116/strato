import StratoShared
import Testing
import Foundation
import Logging
@testable import StratoAgentCore

@Suite("AgentConfig Tests")
struct AgentConfigTests {
    private static let invalidLogLevelMessage =
        "Invalid configuration: log level must be one of trace, debug, info, notice, "
        + "warning, error, critical, got 'verbose'"

    // Helper to create and clean up temporary directories
    func withTempDirectory<T>(_ body: (URL) async throws -> T) async rethrows -> T {
        let tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("agent-config-tests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)

        defer {
            try? FileManager.default.removeItem(at: tempDirectory)
        }

        return try await body(tempDirectory)
    }

    private func loadConfig(from path: String) async throws -> AgentConfig {
        try await AgentConfig.load(from: path, environmentVariables: [:])
    }

    private func loadDefaultConfig(searchPaths: [String]) async throws -> AgentConfig {
        try await AgentConfig.loadDefaultConfig(
            searchPaths: searchPaths,
            environmentVariables: [:])
    }

    @Test(
        "Full-refetch configuration retains the 1–300 second bounds",
        arguments: [(-1, 1), (0, 1), (1, 1), (240, 240), (300, 300), (600, 300)])
    func fullRefetchBounds(seconds: Int, expectedSeconds: Int) {
        let config = AgentConfig(
            controlPlaneURL: "ws://localhost:8080/agent/ws", desiredStateFullRefetchSeconds: seconds)
        #expect(config.desiredStateFullRefetchInterval == .seconds(expectedSeconds))
    }

    // MARK: - Storage paths

    @Test("Load volume_storage_dir alongside vm_storage_dir")
    func loadVolumeStorageDir() async throws {
        try await withTempDirectory { tempDirectory in
            let tomlContent = """
                control_plane_url = "ws://localhost:8080/agent/ws"
                vm_storage_dir = "/srv/strato/vms"
                volume_storage_dir = "/srv/strato/volumes"
                """
            let configPath = tempDirectory.appendingPathComponent("config.toml").path
            try tomlContent.write(toFile: configPath, atomically: true, encoding: .utf8)

            let config = try await loadConfig(from: configPath)

            #expect(config.vmStoragePath == "/srv/strato/vms")
            #expect(config.volumeStoragePath == "/srv/strato/volumes")
        }
    }

    @Test("Suspension restore timeout loads at the supported boundaries", arguments: [5, 1200])
    func suspensionRestoreTimeoutLoads(seconds: Int) async throws {
        try await withTempDirectory { directory in
            let path = directory.appendingPathComponent("config.toml").path
            try
                "control_plane_url = \"ws://localhost:8080/agent/ws\"\nsandbox_suspension_restore_timeout_seconds = \(seconds)\n"
                .write(toFile: path, atomically: true, encoding: .utf8)
            #expect(try await loadConfig(from: path).sandboxSuspensionRestoreTimeoutSeconds == seconds)
        }
    }

    @Test("Invalid suspension restore timeouts fail configuration", arguments: [0, 4, 1201])
    func suspensionRestoreTimeoutRejects(seconds: Int) async throws {
        try await withTempDirectory { directory in
            let path = directory.appendingPathComponent("config.toml").path
            try
                "control_plane_url = \"ws://localhost:8080/agent/ws\"\nsandbox_suspension_restore_timeout_seconds = \(seconds)\n"
                .write(toFile: path, atomically: true, encoding: .utf8)
            await #expect(throws: AgentConfigError.self) { try await loadConfig(from: path) }
        }
    }

    @Test("Idle policy is disabled by default and configuration reaches runtime values")
    func idlePolicyConfiguration() async throws {
        #expect(!AgentConfig(controlPlaneURL: "ws://localhost").resolvedSandboxIdlePolicy.enabled)
        try await withTempDirectory { directory in
            let id = UUID()
            let path = directory.appendingPathComponent("config.toml").path
            let toml = """
                control_plane_url = "ws://localhost:8080/agent/ws"
                sandbox_idle_suspend_enabled = true
                sandbox_idle_seconds = 42
                sandbox_minimum_residency_seconds = 15
                sandbox_suspension_restore_timeout_seconds = 90
                sandbox_idle_excluded_sandbox_ids = ["\(id.uuidString)"]
                """
            try toml.write(toFile: path, atomically: true, encoding: .utf8)
            let policy = try await loadConfig(from: path).resolvedSandboxIdlePolicy
            #expect(policy.enabled)
            #expect(policy.idleSeconds == 42)
            #expect(policy.minimumResidencySeconds == 15)
            #expect(policy.restoreTimeoutSeconds == 90)
            #expect(policy.excludedSandboxIDs.values == [id.uuidString])
        }
    }

    @Test(
        "Invalid idle thresholds or exclusions refuse configuration",
        arguments: [
            "sandbox_idle_seconds = 0", "sandbox_minimum_residency_seconds = -1",
            "sandbox_idle_excluded_sandbox_ids = [\"bad-id\"]",
        ])
    func invalidIdleConfiguration(setting: String) async throws {
        try await withTempDirectory { directory in
            let path = directory.appendingPathComponent("config.toml").path
            try "control_plane_url = \"ws://localhost:8080/agent/ws\"\n\(setting)\n".write(
                toFile: path, atomically: true, encoding: .utf8)
            await #expect(throws: AgentConfigError.self) { try await loadConfig(from: path) }
        }
    }

    // MARK: - Warm start (issue #426)

    @Test("Load warm-start settings")
    func loadWarmStartSettings() async throws {
        try await withTempDirectory { tempDirectory in
            let tomlContent = """
                control_plane_url = "ws://localhost:8080/agent/ws"
                sandbox_warm_start = false
                sandbox_warm_cache_max_size_gb = 40
                """
            let configPath = tempDirectory.appendingPathComponent("config.toml").path
            try tomlContent.write(toFile: configPath, atomically: true, encoding: .utf8)

            let config = try await loadConfig(from: configPath)

            #expect(config.sandboxWarmStart == false, "the documented kill switch must actually load")
            #expect(config.sandboxWarmCacheMaxSizeGB == 40)
            let budgetBytes: Int64? = config.sandboxWarmCacheMaxSizeBytes
            #expect(budgetBytes == Int64(40) * 1024 * 1024 * 1024)
        }
    }

    @Test("A non-positive warm cache budget is rejected")
    func nonPositiveWarmCacheBudgetRejected() async throws {
        try await withTempDirectory { tempDirectory in
            let tomlContent = """
                control_plane_url = "ws://localhost:8080/agent/ws"
                sandbox_warm_cache_max_size_gb = 0
                """
            let configPath = tempDirectory.appendingPathComponent("config.toml").path
            try tomlContent.write(toFile: configPath, atomically: true, encoding: .utf8)

            await #expect(throws: AgentConfigError.self) {
                try await loadConfig(from: configPath)
            }
        }
    }

    // MARK: - Pinned control-plane SPIFFE ID (issue #552)

    @Test("control_plane_spiffe_id defaults to spiffe://<trust_domain>/control-plane")
    func controlPlaneSPIFFEIDDefault() async throws {
        try await withTempDirectory { tempDirectory in
            let tomlContent = """
                control_plane_url = "wss://cp.example:8443/agent/ws"
                [spiffe]
                enabled = true
                trust_domain = "prod.example.com"
                """
            let configPath = tempDirectory.appendingPathComponent("config.toml").path
            try tomlContent.write(toFile: configPath, atomically: true, encoding: .utf8)

            let config = try await loadConfig(from: configPath)

            let spiffe = try #require(config.spiffe)
            #expect(spiffe.controlPlaneSPIFFEID == nil)
            #expect(spiffe.resolvedControlPlaneSPIFFEID == "spiffe://prod.example.com/control-plane")
        }
    }

    @Test("control_plane_spiffe_id defaults from the default trust domain when unset")
    func controlPlaneSPIFFEIDDefaultTrustDomain() {
        let spiffe = SPIFFEConfig(enabled: true)
        #expect(spiffe.resolvedControlPlaneSPIFFEID == "spiffe://strato.local/control-plane")
    }

    @Test("An explicit control_plane_spiffe_id overrides the derived default")
    func controlPlaneSPIFFEIDOverride() async throws {
        try await withTempDirectory { tempDirectory in
            let tomlContent = """
                control_plane_url = "wss://cp.example:8443/agent/ws"
                [spiffe]
                enabled = true
                trust_domain = "prod.example.com"
                control_plane_spiffe_id = "spiffe://prod.example.com/cp/primary"
                """
            let configPath = tempDirectory.appendingPathComponent("config.toml").path
            try tomlContent.write(toFile: configPath, atomically: true, encoding: .utf8)

            let config = try await loadConfig(from: configPath)

            let spiffe = try #require(config.spiffe)
            #expect(spiffe.resolvedControlPlaneSPIFFEID == "spiffe://prod.example.com/cp/primary")
        }
    }

    @Test(
        "A malformed control_plane_spiffe_id is rejected at load",
        arguments: [
            "control-plane",  // no scheme
            "https://prod.example.com/control-plane",  // wrong scheme
            "spiffe://",  // no trust domain
            "spiffe:///control-plane",  // empty trust domain
            "spiffe://prod.example.com",  // no workload path
            "spiffe://prod.example.com/",  // empty workload path
        ])
    func malformedControlPlaneSPIFFEIDRejected(id: String) async throws {
        try await withTempDirectory { tempDirectory in
            let tomlContent = """
                control_plane_url = "wss://cp.example:8443/agent/ws"
                [spiffe]
                enabled = true
                control_plane_spiffe_id = "\(id)"
                """
            let configPath = tempDirectory.appendingPathComponent("config.toml").path
            try tomlContent.write(toFile: configPath, atomically: true, encoding: .utf8)

            await #expect(throws: AgentConfigError.self) {
                try await loadConfig(from: configPath)
            }
        }
    }

    @Test("An empty trust_domain is rejected rather than deriving a malformed pinned ID")
    func emptyTrustDomainRejected() async throws {
        // Without an explicit control_plane_spiffe_id the pinned identity is
        // derived, so validating only the override would let this through and
        // surface as every handshake failing with a pin mismatch.
        try await withTempDirectory { tempDirectory in
            let tomlContent = """
                control_plane_url = "wss://cp.example:8443/agent/ws"
                [spiffe]
                enabled = true
                trust_domain = ""
                """
            let configPath = tempDirectory.appendingPathComponent("config.toml").path
            try tomlContent.write(toFile: configPath, atomically: true, encoding: .utf8)

            await #expect(throws: AgentConfigError.self) {
                try await loadConfig(from: configPath)
            }
        }
    }

    @Test(
        "isWellFormedSPIFFEID accepts full SPIFFE IDs",
        arguments: [
            "spiffe://strato.local/control-plane",
            "spiffe://prod.example.com/cp/primary",
            "spiffe://td/a",
        ])
    func wellFormedSPIFFEIDAccepted(id: String) {
        #expect(SPIFFEConfig.isWellFormedSPIFFEID(id))
    }

    // MARK: - Image cache settings

    @Test("Load image cache settings")
    func loadImageCacheSettings() async throws {
        try await withTempDirectory { tempDirectory in
            let tomlContent = """
                control_plane_url = "ws://localhost:8080/agent/ws"
                image_cache_dir = "/mnt/big/strato-images"
                image_cache_max_size_gb = 50
                sandbox_image_cache_dir = "/mnt/big/strato-sandbox-images"
                sandbox_image_cache_max_size_gb = 20
                """
            let configPath = tempDirectory.appendingPathComponent("config.toml").path
            try tomlContent.write(toFile: configPath, atomically: true, encoding: .utf8)

            let config = try await loadConfig(from: configPath)

            let expectedImageBytes: Int64 = 50 * 1024 * 1024 * 1024
            let expectedSandboxBytes: Int64 = 20 * 1024 * 1024 * 1024
            #expect(config.imageCacheDir == "/mnt/big/strato-images")
            #expect(config.imageCacheMaxSizeGB == 50)
            #expect(config.imageCacheMaxSizeBytes == expectedImageBytes)
            #expect(config.sandboxImageCacheDir == "/mnt/big/strato-sandbox-images")
            #expect(config.sandboxImageCacheMaxSizeGB == 20)
            #expect(config.sandboxImageCacheMaxSizeBytes == expectedSandboxBytes)
        }
    }

    @Test("Non-positive cache budgets are rejected")
    func nonPositiveCacheBudgetRejected() async throws {
        try await withTempDirectory { tempDirectory in
            for key in ["image_cache_max_size_gb", "sandbox_image_cache_max_size_gb"] {
                let tomlContent = """
                    control_plane_url = "ws://localhost:8080/agent/ws"
                    \(key) = 0
                    """
                let configPath = tempDirectory.appendingPathComponent("config.toml").path
                try tomlContent.write(toFile: configPath, atomically: true, encoding: .utf8)

                await #expect(throws: AgentConfigError.self) {
                    try await loadConfig(from: configPath)
                }
            }
        }
    }

    // MARK: - Sandbox jailer settings (issue #425)

    @Test("host memory reserve defaults, zero, and bounds")
    func hostMemoryReserve() async throws {
        try await withTempDirectory { directory in
            let path = directory.appendingPathComponent("config.toml").path
            try "control_plane_url = \"ws://x:8080/agent/ws\"".write(toFile: path, atomically: true, encoding: .utf8)
            #expect(try await loadConfig(from: path).hostMemoryReserveBytes == 1024 * 1024 * 1024)
            for reserve in [0, 2048] {
                try "control_plane_url = \"ws://x:8080/agent/ws\"\nhost_memory_reserve_mb = \(reserve)".write(
                    toFile: path, atomically: true, encoding: .utf8)
                #expect(try await loadConfig(from: path).hostMemoryReserveBytes == Int64(reserve) * 1024 * 1024)
            }
            try "control_plane_url = \"ws://x:8080/agent/ws\"\nhost_memory_reserve_mb = -1".write(
                toFile: path, atomically: true, encoding: .utf8)
            await #expect(throws: AgentConfigError.self) { try await loadConfig(from: path) }
        }
    }

    @Test("QEMU memory overhead defaults to 512 MiB and loads valid bounds")
    func qemuMemoryOverhead() async throws {
        try await withTempDirectory { tempDirectory in
            let configPath = tempDirectory.appendingPathComponent("config.toml").path
            try "control_plane_url = \"ws://x:8080/agent/ws\"".write(
                toFile: configPath, atomically: true, encoding: .utf8)
            var config = try await loadConfig(from: configPath)
            #expect(config.qemuMemoryOverheadMB == nil)
            #expect(config.qemuMemoryOverheadBytes == 512 * 1024 * 1024)

            for value in [128, 4096] {
                try """
                control_plane_url = "ws://x:8080/agent/ws"
                qemu_memory_overhead_mb = \(value)
                """.write(toFile: configPath, atomically: true, encoding: .utf8)
                config = try await loadConfig(from: configPath)
                #expect(config.qemuMemoryOverheadMB == value)
            }
        }
    }

    @Test("QEMU memory overhead rejects values outside 128 through 4096 MiB")
    func invalidQEMUMemoryOverhead() async throws {
        try await withTempDirectory { tempDirectory in
            let configPath = tempDirectory.appendingPathComponent("config.toml").path
            for value in [127, 4097] {
                try """
                control_plane_url = "ws://x:8080/agent/ws"
                qemu_memory_overhead_mb = \(value)
                """.write(toFile: configPath, atomically: true, encoding: .utf8)
                await #expect(throws: AgentConfigError.self) {
                    try await loadConfig(from: configPath)
                }
            }
        }
    }

    @Test("Load sandbox jailer settings")
    func loadSandboxJailerSettings() async throws {
        try await withTempDirectory { tempDirectory in
            let tomlContent = """
                control_plane_url = "ws://localhost:8080/agent/ws"
                sandbox_jailer_mode = "required"
                sandbox_jailer_binary_path = "/opt/fc/jailer"
                sandbox_jailer_chroot_dir = "/srv/jails"
                sandbox_jailer_uid_base = 200000
                """
            let configPath = tempDirectory.appendingPathComponent("config.toml").path
            try tomlContent.write(toFile: configPath, atomically: true, encoding: .utf8)

            let config = try await loadConfig(from: configPath)

            #expect(config.sandboxJailerMode == .required)
            #expect(config.sandboxJailerBinaryPath == "/opt/fc/jailer")
            #expect(config.sandboxJailerChrootDir == "/srv/jails")
            #expect(config.sandboxJailerUidBase == 200_000)
        }
    }

    @Test(
        "Retired settings fail as unknown",
        arguments: [
            ("qemu_driver", "\"process\""),
            ("qemu_binary_path", "\"/usr/bin/qemu-system-x86_64\""),
            ("swtpm_binary_path", "\"/usr/bin/swtpm\""),
            ("qemu_socket_dir", "\"/run/strato/qemu\""),
            ("desired_state_pull", "true"),
        ])
    func retiredSettingsRejected(key: String, value: String) async throws {
        try await withTempDirectory { tempDirectory in
            let configPath = tempDirectory.appendingPathComponent("config.toml").path
            try """
            control_plane_url = "ws://localhost:8080/agent/ws"
            \(key) = \(value)
            """.write(toFile: configPath, atomically: true, encoding: .utf8)

            await #expect {
                try await loadConfig(from: configPath)
            } throws: { error in
                error.localizedDescription == "Invalid configuration: unknown setting '\(key)'"
            }
        }
    }

    @Test(
        "Unknown top-level and nested settings fail clearly",
        arguments: [
            ("log_levle", "\"debug\""),
            ("spiffe.trust_domian", "\"strato.local\""),
        ])
    func unknownSettingsRejected(key: String, value: String) async throws {
        try await withTempDirectory { tempDirectory in
            let configPath = tempDirectory.appendingPathComponent("config.toml").path
            try """
            control_plane_url = "ws://localhost:8080/agent/ws"
            \(key) = \(value)
            """.write(toFile: configPath, atomically: true, encoding: .utf8)

            await #expect {
                try await loadConfig(from: configPath)
            } throws: { error in
                error.localizedDescription == "Invalid configuration: unknown setting '\(key)'"
            }
        }
    }

    @Test("Unknown sections fail clearly even when empty")
    func unknownSectionRejected() async throws {
        try await withTempDirectory { tempDirectory in
            let configPath = tempDirectory.appendingPathComponent("config.toml").path
            try """
            control_plane_url = "ws://localhost:8080/agent/ws"
            [obsolete]
            """.write(toFile: configPath, atomically: true, encoding: .utf8)

            await #expect {
                try await loadConfig(from: configPath)
            } throws: { error in
                error.localizedDescription == "Invalid configuration: unknown section '[obsolete]'"
            }
        }
    }

    @Test("A misspelled sandbox_jailer_mode is rejected, never silently weakened to auto")
    func invalidSandboxJailerModeRejected() async throws {
        try await withTempDirectory { tempDirectory in
            let tomlContent = """
                control_plane_url = "ws://localhost:8080/agent/ws"
                sandbox_jailer_mode = "requierd"
                """
            let configPath = tempDirectory.appendingPathComponent("config.toml").path
            try tomlContent.write(toFile: configPath, atomically: true, encoding: .utf8)

            await #expect(throws: AgentConfigError.self) {
                try await loadConfig(from: configPath)
            }
        }
    }

    @Test("A uid base without room for the per-sandbox range is rejected")
    func invalidSandboxJailerUidBaseRejected() async throws {
        try await withTempDirectory { tempDirectory in
            for bad in ["0", "-5", "65535", "4294901760", "4294967295"] {
                let tomlContent = """
                    control_plane_url = "ws://localhost:8080/agent/ws"
                    sandbox_jailer_uid_base = \(bad)
                    """
                let configPath = tempDirectory.appendingPathComponent("config.toml").path
                try tomlContent.write(toFile: configPath, atomically: true, encoding: .utf8)

                await #expect(throws: AgentConfigError.self) {
                    try await loadConfig(from: configPath)
                }
            }
        }
    }

    @Test("The jailer uid base accepts the configured floor and highest non-wrapping range")
    func sandboxJailerUidBaseBoundariesAccepted() async throws {
        try await withTempDirectory { tempDirectory in
            for accepted in ["65536", "4294901759"] {
                let tomlContent = """
                    control_plane_url = "ws://localhost:8080/agent/ws"
                    sandbox_jailer_uid_base = \(accepted)
                    """
                let configPath = tempDirectory.appendingPathComponent("config.toml").path
                try tomlContent.write(toFile: configPath, atomically: true, encoding: .utf8)

                let config = try await loadConfig(from: configPath)
                #expect(config.sandboxJailerUidBase == UInt32(accepted))
            }
        }
    }

    @Test("Jailer defaults: binary beside firecracker, chroot under VM storage")
    func sandboxJailerDefaults() async throws {
        // Probe a fixture rather than the host's installs so the result does
        // not depend on whether a real jailer is present on the test machine.
        try await withTempDirectory { tempDirectory in
            let sibling = tempDirectory.appendingPathComponent("bin")
            let wellKnown = tempDirectory.appendingPathComponent("well-known")
            try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: wellKnown, withIntermediateDirectories: true)
            let wellKnownJailer = wellKnown.appendingPathComponent("jailer").path
            try "".write(toFile: wellKnownJailer, atomically: true, encoding: .utf8)

            // Nothing beside firecracker: fall through to the well-known list.
            #expect(
                AgentConfig.defaultSandboxJailerBinaryPath(
                    firecrackerBinaryPath: sibling.appendingPathComponent("firecracker").path,
                    wellKnownPaths: [wellKnownJailer]) == wellKnownJailer)

            // A jailer beside firecracker wins over the well-known locations.
            let siblingJailer = sibling.appendingPathComponent("jailer").path
            try "".write(toFile: siblingJailer, atomically: true, encoding: .utf8)
            #expect(
                AgentConfig.defaultSandboxJailerBinaryPath(
                    firecrackerBinaryPath: sibling.appendingPathComponent("firecracker").path,
                    wellKnownPaths: [wellKnownJailer]) == siblingJailer)
        }

        // No candidate exists: fall back to the sibling path itself.
        #expect(
            AgentConfig.defaultSandboxJailerBinaryPath(
                firecrackerBinaryPath: "/nonexistent/bin/firecracker",
                wellKnownPaths: []) == "/nonexistent/bin/jailer")

        // The fixtures above inject their own candidates, so pin the real
        // probe list too — otherwise emptying or reordering it stays green.
        #expect(AgentConfig.wellKnownSandboxJailerPaths == ["/usr/local/bin/jailer", "/usr/bin/jailer"])

        #expect(
            AgentConfig.defaultSandboxJailerChrootDir(vmStoragePath: "/var/lib/strato/vms")
                == "/var/lib/strato/vms/jailer")
        #expect(AgentConfig.minimumSandboxJailerUidBase == 65_536)
        #expect(AgentConfig.legacySandboxJailerUidBase == 100_000)
        #expect(AgentConfig.defaultSandboxJailerUidBase == 0x7000_0000)
    }

    // MARK: - TOML Loading Tests

    @Test("The checked-in example is a valid agent configuration")
    func loadCheckedInExample() async throws {
        let packageRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let config = try await loadConfig(
            from: packageRoot.appendingPathComponent("config.toml.example").path)

        #expect(config.controlPlaneURL == "wss://localhost:8080/agent/ws")
    }

    @Test("Load valid TOML configuration")
    func loadValidConfig() async throws {
        try await withTempDirectory { tempDirectory in
            let tomlContent = """
                control_plane_url = "ws://localhost:8080/agent/ws"
                log_level = "info"
                network_mode = "ovn"
                enable_kvm = true
                """

            let configPath = tempDirectory.appendingPathComponent("config.toml").path
            try tomlContent.write(toFile: configPath, atomically: true, encoding: .utf8)

            let config = try await loadConfig(from: configPath)

            #expect(config.controlPlaneURL == "ws://localhost:8080/agent/ws")
            #expect(config.logLevel == .info)
            #expect(config.networkMode == .ovn)
            #expect(config.enableKVM == true)
        }
    }

    @Test(
        "TOML wires a valid log threshold",
        arguments: [AgentLogLevel.warning])
    func loadSupportedTOMLLogLevel(_ level: AgentLogLevel) async throws {
        try await withTempDirectory { tempDirectory in
            let configPath = tempDirectory.appendingPathComponent("config.toml").path
            try """
            control_plane_url = "ws://localhost:8080/agent/ws"
            log_level = "\(level.rawValue)"
            """.write(toFile: configPath, atomically: true, encoding: .utf8)

            let config = try await loadConfig(from: configPath)

            #expect(config.logLevel == level)
        }
    }

    @Test("TOML rejects an unsupported log threshold")
    func rejectInvalidTOMLLogLevel() async throws {
        try await withTempDirectory { tempDirectory in
            let configPath = tempDirectory.appendingPathComponent("config.toml").path
            try """
            control_plane_url = "ws://localhost:8080/agent/ws"
            log_level = "verbose"
            """.write(toFile: configPath, atomically: true, encoding: .utf8)

            do {
                _ = try await loadConfig(from: configPath)
                Issue.record("Expected unsupported TOML log level to fail")
            } catch let error as AgentConfigError {
                #expect(error.localizedDescription == Self.invalidLogLevelMessage)
            } catch {
                Issue.record("Expected AgentConfigError, got \(error)")
            }
        }
    }

    @Test("Load OVN chassis bootstrap settings")
    func loadOVNChassisSettings() async throws {
        try await withTempDirectory { tempDirectory in
            let tomlContent = """
                control_plane_url = "ws://localhost:8080/agent/ws"
                network_mode = "ovn"
                ovn_remote = "tcp:central:6642"
                ovn_encap_type = "geneve"
                ovn_encap_ip = "10.0.0.5"
                ovn_bootstrap_chassis = false
                """

            let configPath = tempDirectory.appendingPathComponent("config.toml").path
            try tomlContent.write(toFile: configPath, atomically: true, encoding: .utf8)

            let config = try await loadConfig(from: configPath)

            #expect(config.ovnRemote == "tcp:central:6642")
            #expect(config.ovnEncapType == "geneve")
            #expect(config.ovnEncapIP == "10.0.0.5")
            #expect(config.ovnBootstrapChassis == false)

            let chassis = config.ovnChassisConfig
            #expect(chassis.remote == "tcp:central:6642")
            #expect(chassis.encapIP == "10.0.0.5")
            #expect(!chassis.bootstrapEnabled)
        }
    }

    @Test("Load OVN northbound connection string")
    func loadOVNNorthbound() async throws {
        try await withTempDirectory { tempDirectory in
            let tomlContent = """
                control_plane_url = "ws://localhost:8080/agent/ws"
                network_mode = "ovn"
                ovn_northbound = "tcp:central:6641"
                """
            let configPath = tempDirectory.appendingPathComponent("config.toml").path
            try tomlContent.write(toFile: configPath, atomically: true, encoding: .utf8)

            let config = try await loadConfig(from: configPath)
            #expect(config.ovnNorthbound == "tcp:central:6641")
        }
    }

    @Test(
        "The removed [ovn_dynamic_routing] section says what replaced it",
        arguments: [
            "[ovn_dynamic_routing]", "[ovn_dynamic_routing]\nenabled = false", "ovn_dynamic_routing.enabled = true",
        ])
    func removedDynamicRoutingRejected(section: String) async throws {
        try await withTempDirectory { tempDirectory in
            let configPath = tempDirectory.appendingPathComponent("config.toml").path
            try "control_plane_url = \"ws://localhost:8080/agent/ws\"\n\(section)\n".write(
                toFile: configPath, atomically: true, encoding: .utf8)
            await #expect {
                try await loadConfig(from: configPath)
            } throws: { error in
                error.localizedDescription.contains("[ovn_dynamic_routing] was removed")
            }
        }
    }

    @Test("The removed dynamic routing settings are also refused in the environment")
    func removedDynamicRoutingRejectedInEnvironment() async throws {
        try await withTempDirectory { tempDirectory in
            let configPath = tempDirectory.appendingPathComponent("config.toml").path
            try "control_plane_url = \"ws://localhost:8080/agent/ws\"".write(
                toFile: configPath, atomically: true, encoding: .utf8)
            await #expect {
                try await AgentConfig.load(
                    from: configPath, environmentVariables: ["OVN_DYNAMIC_ROUTING_REDISTRIBUTE": "nat"])
            } throws: { error in
                error.localizedDescription.contains("[ovn_dynamic_routing] was removed")
            }
        }
    }

    @Test("Load [ovn_northbound_tls] with an ssl: endpoint")
    func loadOVNNorthboundTLS() async throws {
        try await withTempDirectory { tempDirectory in
            let tomlContent = """
                control_plane_url = "ws://localhost:8080/agent/ws"
                network_mode = "ovn"
                ovn_northbound = "ssl:central:6641"

                [ovn_northbound_tls]
                ca_cert = "/etc/strato/pki/cacert.pem"
                client_cert = "/etc/strato/pki/agent-cert.pem"
                client_key = "/etc/strato/pki/agent-privkey.pem"
                server_hostname = "central.site.example"
                """
            let configPath = tempDirectory.appendingPathComponent("config.toml").path
            try tomlContent.write(toFile: configPath, atomically: true, encoding: .utf8)

            let config = try await loadConfig(from: configPath)
            let tls = try #require(config.ovnNorthboundTLS)
            #expect(tls.caCertPath == "/etc/strato/pki/cacert.pem")
            #expect(tls.clientCertPath == "/etc/strato/pki/agent-cert.pem")
            #expect(tls.clientKeyPath == "/etc/strato/pki/agent-privkey.pem")
            #expect(tls.serverHostname == "central.site.example")
            // Verification is on unless explicitly disabled.
            #expect(tls.verifyServerCertificate)
            #expect(
                tls.configuredFilePaths == [
                    "/etc/strato/pki/cacert.pem",
                    "/etc/strato/pki/agent-cert.pem",
                    "/etc/strato/pki/agent-privkey.pem",
                ])
        }
    }

    @Test("[ovn_northbound_tls] without an ssl: endpoint is rejected — TLS settings must never be silently ignored")
    func ovnNorthboundTLSRequiresSSLEndpoint() async throws {
        try await withTempDirectory { tempDirectory in
            for endpointLine in ["ovn_northbound = \"tcp:central:6641\"", ""] {
                let tomlContent = """
                    control_plane_url = "ws://localhost:8080/agent/ws"
                    \(endpointLine)

                    [ovn_northbound_tls]
                    ca_cert = "/etc/strato/pki/cacert.pem"
                    """
                let configPath = tempDirectory.appendingPathComponent("config.toml").path
                try tomlContent.write(toFile: configPath, atomically: true, encoding: .utf8)

                await #expect(throws: AgentConfigError.self) {
                    _ = try await loadConfig(from: configPath)
                }
            }
        }
    }

    @Test("A client certificate without its key (or vice versa) is rejected")
    func ovnNorthboundTLSClientPairValidated() async throws {
        try await withTempDirectory { tempDirectory in
            for lonelyKey in ["client_cert", "client_key"] {
                let tomlContent = """
                    control_plane_url = "ws://localhost:8080/agent/ws"
                    ovn_northbound = "ssl:central:6641"

                    [ovn_northbound_tls]
                    \(lonelyKey) = "/etc/strato/pki/half-a-pair.pem"
                    """
                let configPath = tempDirectory.appendingPathComponent("config.toml").path
                try tomlContent.write(toFile: configPath, atomically: true, encoding: .utf8)

                await #expect(throws: AgentConfigError.self) {
                    _ = try await loadConfig(from: configPath)
                }
            }
        }
    }

    @Test("ovn_northbound_tls defaults to nil, and an ssl: endpoint works without it (system trust roots)")
    func ovnNorthboundTLSDefaultsNil() async throws {
        try await withTempDirectory { tempDirectory in
            let tomlContent = """
                control_plane_url = "ws://minimal:8080/ws"
                ovn_northbound = "ssl:central:6641"
                """
            let configPath = tempDirectory.appendingPathComponent("config.toml").path
            try tomlContent.write(toFile: configPath, atomically: true, encoding: .utf8)

            let config = try await loadConfig(from: configPath)
            #expect(config.ovnNorthbound == "ssl:central:6641")
            #expect(config.ovnNorthboundTLS == nil)
        }
    }

    @Test("ovn_northbound defaults to nil (legacy local socket)")
    func ovnNorthboundDefaultsNil() async throws {
        try await withTempDirectory { tempDirectory in
            let tomlContent = """
                control_plane_url = "ws://minimal:8080/ws"
                """
            let configPath = tempDirectory.appendingPathComponent("config.toml").path
            try tomlContent.write(toFile: configPath, atomically: true, encoding: .utf8)

            let config = try await loadConfig(from: configPath)
            #expect(config.ovnNorthbound == nil)
        }
    }

    @Test("A malformed ovn_northbound is rejected at load time")
    func ovnNorthboundValidated() async throws {
        try await withTempDirectory { tempDirectory in
            let tomlContent = """
                control_plane_url = "ws://minimal:8080/ws"
                ovn_northbound = "central:6641"
                """
            let configPath = tempDirectory.appendingPathComponent("config.toml").path
            try tomlContent.write(toFile: configPath, atomically: true, encoding: .utf8)

            await #expect(throws: AgentConfigError.self) {
                _ = try await loadConfig(from: configPath)
            }
        }
    }

    @Test("Chassis bootstrap defaults to enabled when keys are absent")
    func ovnChassisSettingsDefault() async throws {
        try await withTempDirectory { tempDirectory in
            let tomlContent = """
                control_plane_url = "ws://minimal:8080/ws"
                """
            let configPath = tempDirectory.appendingPathComponent("config.toml").path
            try tomlContent.write(toFile: configPath, atomically: true, encoding: .utf8)

            let config = try await loadConfig(from: configPath)
            #expect(config.ovnBootstrapChassis == nil)
            let chassis = config.ovnChassisConfig
            #expect(chassis.bootstrapEnabled)
            #expect(chassis.encapIP == nil)
            #expect(chassis.remote == nil)
        }
    }

    @Test("Load minimal TOML configuration")
    func loadMinimalConfig() async throws {
        try await withTempDirectory { tempDirectory in
            let tomlContent = """
                control_plane_url = "ws://minimal:8080/ws"
                """

            let configPath = tempDirectory.appendingPathComponent("minimal.toml").path
            try tomlContent.write(toFile: configPath, atomically: true, encoding: .utf8)

            let config = try await loadConfig(from: configPath)

            #expect(config.controlPlaneURL == "ws://minimal:8080/ws")
            #expect(config.logLevel == nil)
            #expect(config.networkMode == nil)
        }
    }

    @Test("Load configuration with user network mode")
    func loadConfigWithUserNetworkMode() async throws {
        try await withTempDirectory { tempDirectory in
            let tomlContent = """
                control_plane_url = "ws://localhost:8080/agent/ws"
                network_mode = "user"
                """

            let configPath = tempDirectory.appendingPathComponent("user-mode.toml").path
            try tomlContent.write(toFile: configPath, atomically: true, encoding: .utf8)

            let config = try await loadConfig(from: configPath)

            #expect(config.networkMode == .user)
        }
    }

    // MARK: - Error Handling Tests

    @Test("Loading non-existent config file throws error")
    func loadConfigFileNotFound() async {
        let nonExistentPath = "/tmp/does-not-exist-\(UUID().uuidString).toml"

        await #expect(throws: AgentConfigError.self) {
            try await AgentConfig.load(
                from: nonExistentPath,
                environmentVariables: [
                    "CONTROL_PLANE_URL": "ws://environment:8080/agent/ws"
                ])
        }
    }

    @Test("Loading config without required field throws error")
    func loadConfigMissingRequiredField() async throws {
        try await withTempDirectory { tempDirectory in
            let tomlContent = """
                log_level = "debug"
                """

            let configPath = tempDirectory.appendingPathComponent("missing-url.toml").path
            try tomlContent.write(toFile: configPath, atomically: true, encoding: .utf8)

            await #expect(throws: AgentConfigError.self) {
                try await loadConfig(from: configPath)
            }
        }
    }

    @Test("Loading config with invalid network mode throws error")
    func loadConfigInvalidNetworkMode() async throws {
        try await withTempDirectory { tempDirectory in
            let tomlContent = """
                control_plane_url = "ws://localhost:8080/agent/ws"
                network_mode = "invalid_mode"
                """

            let configPath = tempDirectory.appendingPathComponent("invalid-mode.toml").path
            try tomlContent.write(toFile: configPath, atomically: true, encoding: .utf8)

            await #expect(throws: AgentConfigError.self) {
                try await loadConfig(from: configPath)
            }
        }
    }

    @Test("Loading invalid TOML throws error")
    func loadConfigInvalidTOML() async throws {
        try await withTempDirectory { tempDirectory in
            let invalidToml = """
                control_plane_url = ws://localhost:8080/agent/ws
                [this is not valid toml
                """

            let configPath = tempDirectory.appendingPathComponent("invalid.toml").path
            try invalidToml.write(toFile: configPath, atomically: true, encoding: .utf8)

            await #expect(throws: Error.self) {
                try await loadConfig(from: configPath)
            }
        }
    }

    // MARK: - Default Config Tests

    @Test("Load default configuration")
    func loadDefaultConfig() async throws {
        // Empty search paths: exercise the built-in defaults rather than
        // whatever config file the host operator happens to have installed.
        let config = try await loadDefaultConfig(searchPaths: [])

        #expect(config.controlPlaneURL == "wss://localhost:8443/agent/ws")

        #if os(Linux)
        #expect(config.networkMode == .ovn)
        #expect(config.enableKVM == true)
        #else
        #expect(config.networkMode == .user)
        #expect(config.enableKVM == false)
        #endif

        // The built-in defaults must agree with the fallbacks the CLI applies
        // for an unset key — a divergent copy here silently wins, because it
        // leaves the field non-nil and the `?? AgentConfig.default*` fallback
        // in StratoAgent is never reached.
        #expect(config.vmStoragePath == AgentConfig.defaultVMStoragePath)
    }

    @Test("Default config search skips absent paths but rejects a present invalid file")
    func loadDefaultConfigSearchOrder() async throws {
        try await withTempDirectory { tempDirectory in
            let secondPath = tempDirectory.appendingPathComponent("second.toml").path
            try """
            control_plane_url = "ws://second:8080/agent/ws"
            """.write(toFile: secondPath, atomically: true, encoding: .utf8)

            // An absent file is skipped...
            let missingPath = tempDirectory.appendingPathComponent("missing.toml").path
            let skipped = try await loadDefaultConfig(searchPaths: [missingPath, secondPath])
            #expect(skipped.controlPlaneURL == "ws://second:8080/agent/ws")

            // A present config is authoritative. Syntax errors and missing
            // required settings must not fall through to another file or the
            // built-in defaults.
            let malformedPath = tempDirectory.appendingPathComponent("malformed.toml").path
            try "[this is not valid toml".write(toFile: malformedPath, atomically: true, encoding: .utf8)
            let incompletePath = tempDirectory.appendingPathComponent("incomplete.toml").path
            try "log_level = \"debug\"".write(toFile: incompletePath, atomically: true, encoding: .utf8)

            await #expect(throws: Error.self) {
                try await loadDefaultConfig(
                    searchPaths: [malformedPath, incompletePath, secondPath])
            }
            await #expect(throws: AgentConfigError.self) {
                try await loadDefaultConfig(searchPaths: [incompletePath, secondPath])
            }

            let obsoletePath = tempDirectory.appendingPathComponent("obsolete.toml").path
            try """
            control_plane_url = "ws://obsolete:8080/agent/ws"
            qemu_driver = "process"
            """.write(toFile: obsoletePath, atomically: true, encoding: .utf8)
            await #expect {
                try await loadDefaultConfig(searchPaths: [obsoletePath, secondPath])
            } throws: { error in
                error.localizedDescription
                    == "Invalid configuration: unknown setting 'qemu_driver'"
            }

            // Every path being absent falls through to the built-in defaults.
            let anotherMissingPath = tempDirectory.appendingPathComponent("also-missing.toml").path
            let exhausted = try await loadDefaultConfig(
                searchPaths: [missingPath, anotherMissingPath])
            #expect(exhausted.controlPlaneURL == AgentConfig.builtinDefaults.controlPlaneURL)

            let firstPath = tempDirectory.appendingPathComponent("first.toml").path
            try """
            control_plane_url = "ws://first:8080/agent/ws"
            """.write(toFile: firstPath, atomically: true, encoding: .utf8)

            let first = try await loadDefaultConfig(searchPaths: [firstPath, secondPath])
            #expect(first.controlPlaneURL == "ws://first:8080/agent/ws")
        }
    }

    // MARK: - Environment Configuration Tests

    @Test("Environment values override TOML and absent values fall back to TOML")
    func environmentOverridesTOML() async throws {
        try await withTempDirectory { tempDirectory in
            let configPath = tempDirectory.appendingPathComponent("config.toml").path
            try """
            control_plane_url = "ws://toml:8080/agent/ws"
            log_level = "info"
            network_mode = "ovn"
            enable_kvm = true
            qemu_memory_overhead_mb = 256
            vm_storage_dir = "/toml/vms"

            [spiffe]
            enabled = false
            trust_domain = "toml.example"

            [host_uplink]
            links = ["eth0"]
            """.write(toFile: configPath, atomically: true, encoding: .utf8)

            let config = try await AgentConfig.load(
                from: configPath,
                environmentVariables: [
                    "CONTROL_PLANE_URL": "ws://environment:8080/agent/ws",
                    "LOG_LEVEL": "debug",
                    "NETWORK_MODE": "user",
                    "ENABLE_KVM": "false",
                    "QEMU_MEMORY_OVERHEAD_MB": "768",
                    "SPIFFE_ENABLED": "true",
                    "SPIFFE_TRUST_DOMAIN": "environment.example",
                    "HOST_UPLINK_LINKS": "eth1, eth2=192.0.2.1",
                ])

            #expect(config.controlPlaneURL == "ws://environment:8080/agent/ws")
            #expect(config.logLevel == .debug)
            #expect(config.networkMode == .user)
            #expect(config.enableKVM == false)
            #expect(config.qemuMemoryOverheadMB == 768)
            #expect(config.vmStoragePath == "/toml/vms")
            #expect(config.spiffe?.enabled == true)
            #expect(config.spiffe?.trustDomain == "environment.example")
            #expect(config.hostUplink?.links.map(\.interface) == ["eth1", "eth2"])
        }
    }

    @Test("Environment-only configuration overlays built-in defaults when no file loads")
    func environmentOverlaysBuiltInDefaults() async throws {
        let config = try await AgentConfig.loadDefaultConfig(
            searchPaths: [],
            environmentVariables: [
                "CONTROL_PLANE_URL": "ws://environment:8080/agent/ws",
                "LOG_LEVEL": "trace",
                "SIMULATION_ENABLED": "true",
                "SIMULATION_CPU_CORES": "24",
            ])

        #expect(config.controlPlaneURL == "ws://environment:8080/agent/ws")
        #expect(config.logLevel == .trace)
        #expect(config.vmStoragePath == AgentConfig.defaultVMStoragePath)
        #expect(config.simulation?.enabled == true)
        #expect(config.simulation?.cpuCores == 24)
    }

    @Test(
        "Environment wires a valid log threshold",
        arguments: [AgentLogLevel.warning])
    func loadSupportedEnvironmentLogLevel(_ level: AgentLogLevel) async throws {
        let config = try await AgentConfig.loadDefaultConfig(
            searchPaths: [],
            environmentVariables: ["LOG_LEVEL": level.rawValue])

        #expect(config.logLevel == level)
    }

    @Test("Environment rejects an unsupported log threshold")
    func rejectInvalidEnvironmentLogLevel() async {
        do {
            _ = try await AgentConfig.loadDefaultConfig(
                searchPaths: [],
                environmentVariables: ["LOG_LEVEL": "verbose"])
            Issue.record("Expected unsupported environment log level to fail")
        } catch let error as AgentConfigError {
            #expect(error.localizedDescription == Self.invalidLogLevelMessage)
        } catch {
            Issue.record("Expected AgentConfigError, got \(error)")
        }
    }

    @Test("Invalid environment value reports its logical key")
    func invalidEnvironmentTypeReportsKey() async throws {
        try await withTempDirectory { tempDirectory in
            let configPath = tempDirectory.appendingPathComponent("config.toml").path
            try "control_plane_url = \"ws://toml:8080/agent/ws\"".write(
                toFile: configPath, atomically: true, encoding: .utf8)

            do {
                _ = try await AgentConfig.load(
                    from: configPath,
                    environmentVariables: ["QEMU_MEMORY_OVERHEAD_MB": "not-an-integer"])
                Issue.record("Expected malformed environment configuration to fail")
            } catch AgentConfigError.invalidConfiguration(let message) {
                #expect(message.contains("qemu_memory_overhead_mb"))
            } catch {
                Issue.record("Expected AgentConfigError.invalidConfiguration, got \(error)")
            }
        }
    }

    @Test("Environment values retain enum, bounds, and paired-field validation")
    func invalidEnvironmentSemanticsFail() async throws {
        try await withTempDirectory { tempDirectory in
            let configPath = tempDirectory.appendingPathComponent("config.toml").path
            try "control_plane_url = \"ws://toml:8080/agent/ws\"".write(
                toFile: configPath, atomically: true, encoding: .utf8)

            for environmentVariables in [
                ["NETWORK_MODE": "invalid"],
                ["QEMU_MEMORY_OVERHEAD_MB": "127"],
                ["FIRMWARE_CODE_PATH": "/firmware/code.fd"],
                ["OVN_UPLINK_BRIDGE": "br-ex"],
            ] {
                await #expect(throws: AgentConfigError.self) {
                    _ = try await AgentConfig.load(
                        from: configPath,
                        environmentVariables: environmentVariables)
                }
            }
        }
    }

    @Test("Invalid environment configuration fails when no file loads")
    func invalidEnvironmentFailsWithoutFile() async {
        await #expect(throws: AgentConfigError.self) {
            _ = try await AgentConfig.loadDefaultConfig(
                searchPaths: [],
                environmentVariables: ["NETWORK_MODE": "invalid"])
        }
    }

    @Test("Empty TOML sections do not configure nested settings")
    func emptySectionsHaveNoEffect() async throws {
        try await withTempDirectory { tempDirectory in
            let configPath = tempDirectory.appendingPathComponent("config.toml").path
            try """
            control_plane_url = "ws://toml:8080/agent/ws"

            [simulation]

            [resolver]

            [ovn_uplink]

            [host_uplink]
            """.write(toFile: configPath, atomically: true, encoding: .utf8)

            let config = try await loadConfig(from: configPath)

            #expect(config.simulation == nil)
            #expect(config.resolver == nil)
            #expect(config.ovnUplink == nil)
            #expect(config.hostUplink == nil)
        }
    }

    // MARK: - Telemetry (STR-462)

    @Test("[telemetry] names the collector that receives the agent's metrics")
    func telemetrySection() async throws {
        let config = try await loadConfig(
            toml: """
                control_plane_url = "ws://toml:8080/agent/ws"

                [telemetry]
                otlp_endpoint = "http://127.0.0.1:4318/"
                """)

        let telemetry = try #require(config.telemetry)
        #expect(telemetry.metricsURL == "http://127.0.0.1:4318/v1/metrics")
        #expect(telemetry.tracesURL == nil)
    }

    @Test("Traces go to a receiver of their own, with or without metrics")
    func traceEndpoint() async throws {
        let config = try await loadConfig(
            toml: """
                control_plane_url = "ws://toml:8080/agent/ws"

                [telemetry]
                traces_endpoint = "https://collector.example.com:4318"
                """)
        #expect(config.telemetry?.tracesURL == "https://collector.example.com:4318/v1/traces")
        #expect(config.telemetry?.metricsURL == nil)
    }

    @Test("The installer's environment variable turns the export on without a config section")
    func telemetryFromEnvironment() async throws {
        let config = try await AgentConfig.loadDefaultConfig(
            searchPaths: [],
            environmentVariables: [
                "CONTROL_PLANE_URL": "ws://environment:8080/agent/ws",
                "TELEMETRY_OTLP_ENDPOINT": "http://127.0.0.1:4318",
            ])
        #expect(config.telemetry?.metricsURL == "http://127.0.0.1:4318/v1/metrics")
    }

    @Test("An agent without a collector, or with its metrics off, exports nothing")
    func telemetryIsOptional() async throws {
        let absent = try await loadConfig(toml: "control_plane_url = \"ws://toml:8080/agent/ws\"")
        #expect(absent.telemetry == nil)

        let off = try await loadConfig(
            toml: """
                control_plane_url = "ws://toml:8080/agent/ws"

                [telemetry]
                otlp_endpoint = "http://127.0.0.1:4318"
                metrics = false
                """)
        #expect(off.telemetry?.metricsURL == nil)
    }

    @Test(
        "A [telemetry] section that could never export is refused",
        arguments: [
            "otlp_endpoint = \"127.0.0.1:4318\"", "otlp_endpoint = \"grpc://127.0.0.1:4317\"",
            "otlp_endpoint = \"http://\"", "metrics = true", "traces_endpoint = \"127.0.0.1:4318\"",
        ])
    func invalidTelemetry(setting: String) async throws {
        await #expect(throws: AgentConfigError.self) {
            _ = try await loadConfig(
                toml: "control_plane_url = \"ws://toml:8080/agent/ws\"\n\n[telemetry]\n\(setting)\n")
        }
    }

    // MARK: - Host uplink (STR-433)

    @Test("[host_uplink] holds the network card, loopback and upstream links")
    func hostUplinkSection() async throws {
        let config = try await loadConfig(
            toml: """
                control_plane_url = "ws://toml:8080/agent/ws"

                [host_uplink]
                loopback = "10.255.0.11"
                loopback6 = "fd00:255::11"
                links = ["enp1s0f0", "enp1s0f1=192.0.2.1", "bond0.100=2001:db8::1"]
                path = "kernel"
                """)
        let uplink = try #require(config.hostUplink)
        #expect(uplink.interface == nil)
        #expect(uplink.loopback == IPv4Address("10.255.0.11"))
        #expect(uplink.loopback6 == IPv6Address("fd00:255::11"))
        #expect(
            uplink.links == [
                UplinkLink(interface: "enp1s0f0"),
                UplinkLink(interface: "enp1s0f1", neighbor: UplinkNeighbor("192.0.2.1")),
                UplinkLink(interface: "bond0.100", neighbor: UplinkNeighbor("2001:db8::1")),
            ])
        #expect(uplink.bridge == "br-ex" && uplink.physnet == "physnet-strato")
        #expect(uplink.path == .kernel)
    }

    @Test("[host_uplink] takes the bridge from [ovn_uplink], and the two may not disagree")
    func hostUplinkBridge() async throws {
        func toml(_ hostUplink: String) -> String {
            """
            control_plane_url = "ws://toml:8080/agent/ws"

            [ovn_uplink]
            external_cidr = "203.0.113.2/24"
            bridge = "br-lan"

            [host_uplink]
            \(hostUplink)
            """
        }
        let config = try await loadConfig(toml: toml(#"interface = "enp2s0""#))
        #expect(config.hostUplink == HostUplinkConfig(interface: "enp2s0", bridge: "br-lan"))
        await #expect(throws: AgentConfigError.self) {
            _ = try await loadConfig(toml: toml(#"bridge = "br-ex""#))
        }
    }

    @Test("A peered gateway witness is explicit and works without another host uplink setting")
    func peeredGatewayWitnessConfig() async throws {
        let config = try await loadConfig(
            toml: """
                control_plane_url = "ws://toml:8080/agent/ws"

                [host_uplink]
                peered_gateway_witness = "192.0.2.1"
                """)
        #expect(config.hostUplink?.peeredGatewayWitness == IPv4Address("192.0.2.1"))
        let baseline = try await loadConfig(toml: "control_plane_url = \"ws://toml:8080/agent/ws\"")
        #expect(baseline.hostUplink?.peeredGatewayWitness == nil)
    }

    @Test("A witness-only configuration keeps autodetecting an operator's peered provider bridge")
    func witnessOnlyPreservesBridgeAutodetection() async throws {
        let baseTOML = "control_plane_url = \"ws://toml:8080/agent/ws\""
        let witnessTOML = """
            [host_uplink]
            peered_gateway_witness = "192.0.2.1"
            """
        let baseline = try await loadConfig(toml: baseTOML)
        let witnessOnly = try await loadConfig(toml: baseTOML + "\n\n" + witnessTOML)
        let site = DesiredSiteUplink(
            type: .peered, gatewayCIDR: "203.0.113.1/24", addressPools: [], gatewayHosts: [],
            hosts: [
                SiteUplinkHost(agentId: UUID(), name: "controller", chassisName: "ovn-nc", address: "192.0.2.10"),
                SiteUplinkHost(agentId: UUID(), name: "peer", chassisName: "ovn-b", address: "192.0.2.11"),
            ], sharedAddress: "192.0.2.254")
        let state = HostUplinkState(
            externalIDs: ["ovn-bridge-mappings": "physnet-strato:br-lan", "ovn-monitor-all": "true"],
            bridges: [.init(name: "br-lan")], devices: ["br-lan": .init(), "peer0": .init()],
            routing: HostRouting(
                addresses: [.init(device: "peer0", cidr: "192.0.2.10/24")],
                routes: [.init(destination: "192.0.2.0/24", device: "peer0")],
                devices: ["br-lan", "peer0"]))

        func target(_ config: AgentConfig) throws -> HostUplinkTarget {
            try #require(
                try HostUplinkTarget(
                    site: site, configured: config.ovnUplink, host: config.hostUplink))
        }

        let before = try target(baseline)
        let after = try target(witnessOnly)
        #expect(witnessOnly.hostUplink?.peeredGatewayWitness == IPv4Address("192.0.2.1"))
        #expect(before.bridge == nil)
        #expect(after == before)
        let baselinePlan = HostUplinkPlan(target: before, state: state)
        let witnessPlan = HostUplinkPlan(target: after, state: state)
        #expect(baselinePlan.bridge == "br-lan" && baselinePlan.problem == nil)
        #expect(witnessPlan == baselinePlan)
        #expect(witnessPlan.bridge == "br-lan" && witnessPlan.problem == nil)

        // Other host_uplink settings keep their existing default; an
        // explicitly configured legacy OVN bridge is also still respected.
        let legacy = try await loadConfig(toml: baseTOML + "\n\n[host_uplink]\nlinks = [\"peer0\"]")
        let legacyWithWitness = try await loadConfig(
            toml: baseTOML + "\n\n" + witnessTOML + "\nlinks = [\"peer0\"]")
        #expect(try target(legacy).bridge == "br-ex")
        #expect(try target(legacyWithWitness) == target(legacy))
        let mapped = try await loadConfig(
            toml: baseTOML + "\n\n" + witnessTOML + "\nbridge = \"br-lan\"")
        #expect(try target(mapped).bridge == "br-lan")
        let ovn = """
            [ovn_uplink]
            external_cidr = "203.0.113.2/24"
            bridge = "br-lan"
            """
        let ovnOnly = try await loadConfig(toml: baseTOML + "\n\n" + ovn)
        let ovnWithWitness = try await loadConfig(toml: baseTOML + "\n\n" + ovn + "\n\n" + witnessTOML)
        #expect(try target(ovnWithWitness) == target(ovnOnly))
        #expect(try target(ovnWithWitness).bridge == "br-lan")
    }

    @Test(
        "[host_uplink] refuses values that cannot work",
        arguments: [
            #"path = "ovs""#, #"interface = "enp2s0; reboot""#, #"interface = "a-name-that-is-too-long""#,
            #"bridge = "-br""#, #"physnet = "a:b""#, #"loopback = "10.255.0.11/32""#,
            #"loopback6 = "10.255.0.11""#, #"peered_gateway_witness = "router""#,
            #"peered_gateway_witness = "224.0.0.1""#, #"peered_gateway_witness = "0.0.0.0""#,
            #"peered_gateway_witness = "127.0.0.1""#, #"links = ["enp1s0f0=router"]"#, #"links = ["enp1s0f0="]"#,
            #"links = ["enp1s0f0", "enp1s0f0=192.0.2.1"]"#,
            "interface = \"enp2s0\"\nlinks = [\"enp2s0\"]",
        ])
    func hostUplinkRefusals(settings: String) async {
        await #expect(throws: AgentConfigError.self) {
            _ = try await loadConfig(
                toml: "control_plane_url = \"ws://toml:8080/agent/ws\"\n\n[host_uplink]\n\(settings)")
        }
    }

    @Test("[frr] manage turns off writing FRR's config, and is on when absent")
    func frrSection() async throws {
        let base = "control_plane_url = \"ws://toml:8080/agent/ws\"\n"
        #expect(try await loadConfig(toml: base).manageFRR == nil)
        #expect(try await loadConfig(toml: base + "\n[frr]\nmanage = false\n").manageFRR == false)
        await #expect(throws: AgentConfigError.self) {
            _ = try await loadConfig(toml: base + "\n[frr]\nmanaged = false\n")
        }
    }

    private func loadConfig(toml: String) async throws -> AgentConfig {
        try await withTempDirectory { directory in
            let path = directory.appendingPathComponent("config.toml").path
            try toml.write(toFile: path, atomically: true, encoding: .utf8)
            return try await loadConfig(from: path)
        }
    }

    // MARK: - Error Description Tests

    @Test("AgentConfigError provides descriptive messages")
    func agentConfigErrorDescriptions() {
        let fileNotFoundError = AgentConfigError.configFileNotFound("/test/path")
        #expect(fileNotFoundError.errorDescription?.contains("/test/path") == true)

        let missingFieldError = AgentConfigError.missingRequiredField("test_field")
        #expect(missingFieldError.errorDescription?.contains("test_field") == true)

        let invalidConfigError = AgentConfigError.invalidConfiguration("test message")
        #expect(invalidConfigError.errorDescription?.contains("test message") == true)
    }

    // MARK: - Platform-Specific Configuration Tests

    @Test("The retired HVF setting is rejected instead of silently ignored")
    func rejectsRetiredHVFSetting() async throws {
        try await withTempDirectory { directory in
            let path = directory.appendingPathComponent("retired.toml").path
            try "control_plane_url = \"wss://localhost/agent/ws\"\nenable_hvf = true\n"
                .write(toFile: path, atomically: true, encoding: .utf8)
            await #expect(throws: AgentConfigError.self) {
                try await loadConfig(from: path)
            }
        }
    }

    @Test("Load the teardown guard settings")
    func loadTeardownGuardSettings() async throws {
        try await withTempDirectory { tempDirectory in
            let tomlContent = """
                control_plane_url = "ws://localhost:8080/agent/ws"
                reconcile_teardown_minimum = 10
                reconcile_teardown_percent = 50
                allow_bulk_teardown = true
                """
            let configPath = tempDirectory.appendingPathComponent("config.toml").path
            try tomlContent.write(toFile: configPath, atomically: true, encoding: .utf8)

            let config = try await loadConfig(from: configPath)

            #expect(config.reconcileTeardownMinimum == 10)
            #expect(config.reconcileTeardownPercent == 50)
            #expect(config.allowBulkTeardown == true)
            let guardSettings = config.teardownGuard
            #expect(guardSettings.minimumWorkloads == 10)
            #expect(guardSettings.percentOfPresent == 50)
            #expect(guardSettings.allowBulkTeardown)
        }
    }

    @Test("The teardown guard defaults to on, at 3 workloads and 25%")
    func teardownGuardDefaults() async throws {
        try await withTempDirectory { tempDirectory in
            let configPath = tempDirectory.appendingPathComponent("config.toml").path
            try "control_plane_url = \"ws://x:8080/agent/ws\"".write(
                toFile: configPath, atomically: true, encoding: .utf8)

            let config = try await loadConfig(from: configPath)

            #expect(config.reconcileTeardownMinimum == nil)
            #expect(config.allowBulkTeardown == nil)
            let guardSettings = config.teardownGuard
            #expect(guardSettings.minimumWorkloads == 3)
            #expect(guardSettings.percentOfPresent == 25)
            #expect(!guardSettings.allowBulkTeardown)
            // The point of the defaults: a host losing everything is refused,
            // while a couple of strays on a small host are not.
            #expect(guardSettings.refusal(teardowns: 8, present: 8) != nil)
            #expect(guardSettings.refusal(teardowns: 3, present: 3) == nil)
            #expect(guardSettings.refusal(teardowns: 4, present: 40) == nil)
        }
    }
}
