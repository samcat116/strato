import Foundation
import StratoAgentTestSupport
import NIOConcurrencyHelpers
import StratoShared
import Testing

@testable import StratoAgentCore

@Suite("Setting a host up again")
struct HostSetupInstallerTests {
    private func installer(_ setup: HostSetupTestHost, version: String = "v0.1.8") -> HostSetupInstaller {
        HostSetupInstaller(
            host: setup.host, architecture: .x86_64, version: version, pollInterval: .milliseconds(1), log: { _ in })
    }

    private func upToDateHost() throws -> HostSetupTestHost {
        var setup = try HostSetupTestHost()
        try setup.bringUpToDate()
        return setup
    }

    /// Every file in `/etc`, by path.
    private func files(_ setup: HostSetupTestHost) throws -> [String: String] {
        let etc = setup.root + "/etc"
        return try FileManager.default.subpathsOfDirectory(atPath: etc).reduce(into: [:]) { files, path in
            files[path] = try? String(contentsOfFile: "\(etc)/\(path)", encoding: .utf8)
        }
    }

    @Test("A host from an older release ends up like a new one, and a second run changes nothing")
    func olderRelease() async throws {
        let setup = try HostSetupTestHost()
        defer { setup.remove() }
        try setup.write("read so far", to: "/var/lib/alloy/positions")
        let done = try await installer(setup).run(.everything)
        #expect(
            done.map(\.id) == [
                "service-protection", "apparmor", "strato-agent.service", "alloy", "alloy-service",
                "spiffe-helper-config",
            ])

        let plan = try await installer(setup).plan()
        #expect(plan.changes.isEmpty)
        #expect(plan.appliedVersion == "v0.1.8")
        #expect(plan.makesChanges == HostSetupInstaller.canChangeThisHost)
        #expect(plan.recentChanges.map(\.id) == done.map(\.id))
        #expect(plan.recentChanges.allSatisfy { !$0.automatic && $0.version == "v0.1.8" })
        let unit = try setup.text(HostSetupPaths.unit("strato-agent.service"))
        #expect(unit.contains("TimeoutStopSec=30\nLimitNOFILE=8192:524288\n\n[Install]\n"))
        #expect(!setup.host.exists(HostSetupPaths.unit("alloy.service")))
        #expect(try setup.text("/var/lib/strato/alloy/positions") == "read so far")
        #expect(try setup.text(HostSetupPaths.alloyConfig).contains("/var/lib/strato/alloy/certs/svid.pem"))
        #expect(try setup.text(HostSetupPaths.helperConfig).contains(#"cert_dir = "/var/lib/strato/alloy/certs""#))
        // The first run's choices are written down now, with what nobody had to say.
        let choices = try String(
            contentsOf: HostSetupTestHost.fixtures.appendingPathComponent("host-v0.1.6-choices.conf"), encoding: .utf8)
        #expect(try setup.text(HostSetupOptions.path).hasSuffix(choices + "applied_version = v0.1.8\n"))
        #expect(
            setup.commands == [
                "systemctl daemon-reload", "systemctl disable --now alloy.service", "systemctl daemon-reload",
                "systemctl enable spiffe-helper.service", "systemctl reset-failed spiffe-helper.service",
                "systemctl restart spiffe-helper.service", "systemctl enable strato-alloy.service",
                "systemctl reset-failed strato-alloy.service", "systemctl restart strato-alloy.service",
            ])

        setup.forgetCommands()
        let before = try files(setup)
        #expect(try await installer(setup).run(.everything).isEmpty)
        #expect(setup.commands.isEmpty)
        #expect(try files(setup) == before)
    }

    @Test("The checked Tayga asset installs directly and the next run recognizes the version")
    func installTayga() async throws {
        var setup = try upToDateHost()
        defer { setup.remove() }
        setup.versions["/usr/local/bin/tayga"] = nil
        #expect(try await installer(setup).run(.everything).map(\.id) == ["tayga"])
        #expect(try await installer(setup).plan().changes.isEmpty)
    }

    @Test("Firecracker and its jailer go to a folder of their version, and an earlier version stays")
    func installFirecracker() async throws {
        let setup = try upToDateHost()
        defer { setup.remove() }
        try setup.write("telemetry = yes\nsandbox_guest = yes\n", to: HostSetupOptions.path)
        let earlier = FirecrackerInstallations.directory(ofVersion: "1.16.2")
        try setup.write("earlier", to: "\(earlier)/firecracker")
        #expect(try await installer(setup).run(.automatic).map(\.id) == ["firecracker"])
        let directory = FirecrackerInstallations.directory(ofVersion: "1.19.0")
        #expect(
            try FileManager.default.contentsOfDirectory(atPath: setup.root + directory).sorted()
                == ["firecracker", "jailer"])
        #expect(await setup.host.version(of: "\(directory)/firecracker") == "1.19.0")
        #expect(await setup.host.version(of: "\(directory)/jailer") == "1.19.0")
        // Root runs them, so they don't belong to the user from the archive.
        for program in ["firecracker", "jailer"] {
            let attributes = try FileManager.default.attributesOfItem(atPath: "\(setup.root)\(directory)/\(program)")
            #expect((attributes[.ownerAccountID] as? NSNumber)?.uint32Value == geteuid())
        }
        #expect(try setup.text("\(earlier)/firecracker") == "earlier")
        // The agent and its VMs go on as they are.
        #expect(setup.commands.isEmpty)
        #expect(try await installer(setup).plan().changes.isEmpty)
    }

    @Test("Without an operator, only what nobody notices happens")
    func automatic() async throws {
        var setup = try upToDateHost()
        defer { setup.remove() }
        setup.versions["/usr/local/bin/coredns"] = "CoreDNS-1.11.1"
        setup.versions["/usr/local/bin/spire-agent"] = "1.15.2"
        // In the way of a step for an operator, so not in the way here.
        setup.libvirtVersion = "10.0.0"
        try setup.write("bgpd=no\n", to: HostSetupPaths.frrDaemons)
        try setup.write("telemetry = yes\napplied_version = v0.1.7\n", to: HostSetupOptions.path)
        #expect(try await installer(setup).run(.automatic).map(\.id) == ["coredns"])
        #expect(setup.commands.isEmpty)
        #expect(await setup.host.version(of: "/usr/local/bin/coredns", arguments: ["-version"]) == "1.12.0")
        let left = try await installer(setup).plan()
        #expect(left.changes.map(\.id) == ["libvirt-version", "frr-daemons", "spire-agent"])
        // Not this release's setup yet.
        #expect(left.appliedVersion == "v0.1.7")
        let record = HostSetupRecord.read(from: setup.host)
        #expect(record.changes.map(\.id) == ["coredns"])
        #expect(record.changes.first?.automatic == true)
        #expect(try FileManager.default.contentsOfDirectory(atPath: setup.root + "/usr/local/bin") == ["coredns"])
    }

    @Test("Without an operator, a step that something is in the way of waits, and so do the steps that belong to it")
    func automaticConflict() async throws {
        let setup = try HostSetupTestHost()
        defer { setup.remove() }
        // Something else manages Alloy's config, and the agent's unit isn't part of that.
        let helper = setup.root + HostSetupPaths.helperConfig
        try FileManager.default.moveItem(atPath: helper, toPath: helper + ".managed")
        try FileManager.default.createSymbolicLink(atPath: helper, withDestinationPath: helper + ".managed")
        let done = try await installer(setup).run(.automatic)
        #expect(done.map(\.id) == ["service-protection", "apparmor", "strato-agent.service"])
        let left = try await installer(setup).plan().changes
        #expect(left.map(\.id) == ["alloy", "alloy-service", "spiffe-helper-config"])
        #expect(left[0].conflict.hasPrefix("It waits for another step: "))
        #expect(left[2].conflict.contains("is a link"))
        #expect(try await installer(setup).run(.automatic).isEmpty)
    }

    @Test("Strato waits for an operator who is setting the host up, and an operator doesn't wait")
    func waitsForLock() async throws {
        let setup = try HostSetupTestHost()
        defer { setup.remove() }
        var lock = try HostSetupLock(host: setup.host)
        #expect(lock != nil)
        let automatic = Task { try await installer(setup).run(.automatic) }
        try await Task.sleep(for: .milliseconds(20))
        #expect(HostSetupRecord.read(from: setup.host).changes.isEmpty)
        lock = nil
        #expect(try await automatic.value.isEmpty == false)
    }

    @Test("Without an operator, a host that the installer didn't set up stays, and unreadable choices are an error")
    func automaticPlan() async throws {
        let setup = try upToDateHost()
        defer { setup.remove() }
        #expect(try await installer(setup).automaticPlan()?.mode == "managed")
        try setup.write("mode = mine\n", to: HostSetupOptions.path)
        await #expect(throws: HostSetupOptions.ReadError.unknownValue(key: "mode", value: "mine")) {
            try await installer(setup).automaticPlan()
        }
        try setup.write("mode = managed\n", to: HostSetupOptions.path)
        try setup.delete(HostSetupPaths.spireConfig)
        #expect(try await installer(setup).automaticPlan() == nil)
    }

    @Test("Something in the way stops everything before the first change")
    func conflict() async throws {
        var setup = try HostSetupTestHost()
        defer { setup.remove() }
        setup.libvirtVersion = "10.0.0"
        let before = try files(setup)
        await #expect {
            try await installer(setup).run(.everything)
        } throws: { error in
            guard case .conflicts(let changes) = error as? HostSetupInstaller.Failure else { return false }
            return changes.map(\.id) == ["libvirt-version"]
        }
        #expect(try files(setup) == before)
        #expect(setup.commands.isEmpty)
    }

    @Test("A download that doesn't match its checksum changes nothing")
    func wrongChecksum() async throws {
        var setup = try HostSetupTestHost()
        defer { setup.remove() }
        // Its checksum is in the list, and the test's release isn't the real one.
        setup.versions["/usr/local/bin/spiffe-helper"] = "0.10.0"
        let before = try files(setup)
        await #expect(
            throws: HostSetupInstaller.Failure.notStarted(
                "Nothing was changed, because spiffe-helper_v0.11.0_Linux-x86_64.tar.gz doesn't match its checksum, "
                    + "so it wasn't installed")
        ) { try await installer(setup).run(.everything) }
        #expect(try files(setup) == before)
        #expect(!setup.host.exists("/usr/local/lib/strato/alloy"))
        #expect(try FileManager.default.contentsOfDirectory(atPath: setup.root + "/usr/local/lib/strato").isEmpty)
    }

    @Test("A release that was replaced together with its published checksum isn't installed")
    func replacedRelease() async throws {
        var setup = try upToDateHost()
        defer { setup.remove() }
        setup.versions["/usr/local/bin/coredns"] = "CoreDNS-1.11.1"
        setup.replaceReleases()
        await #expect(
            throws: HostSetupInstaller.Failure.notStarted(
                "Nothing was changed, because coredns_1.12.0_linux_amd64.tgz doesn't match its checksum, "
                    + "so it wasn't installed")
        ) { try await installer(setup).run(.automatic) }
        #expect(!setup.host.exists("/usr/local/bin/coredns"))
    }

    @Test("A service that doesn't come back gets its earlier files, and a later run tries again")
    func rollBack() async throws {
        let setup = try HostSetupTestHost()
        defer { setup.remove() }
        try setup.write("read so far", to: "/var/lib/alloy/positions")
        setup.breakServices("strato-alloy.service")
        let before = try files(setup)
        await #expect {
            try await installer(setup).run(.everything)
        } throws: { error in
            let error = error as? HostSetupInstaller.Interrupted
            guard case .failed(let step, let reason, let wasUndone) = error?.reason as? HostSetupInstaller.Failure
            else {
                return false
            }
            return step.hasPrefix("Move Strato's Alloy") && reason.contains("journalctl -u strato-alloy.service")
                && wasUndone
        }
        let after = try files(setup)
        for path in [
            "alloy/config.alloy", "spiffe-helper/helper.conf", "systemd/system/alloy.service",
            "systemd/system/strato-alloy.service", "strato/alloy/config.alloy",
        ] { #expect(after[path] == before[path], "\(path)") }
        #expect(try setup.text("/var/lib/alloy/positions") == "read so far")
        #expect(!setup.host.exists(HostSetupPaths.alloy))
        #expect(
            setup.commands.suffix(7) == [
                "systemctl disable --now strato-alloy.service", "systemctl daemon-reload",
                "systemctl enable --now alloy.service", "systemctl daemon-reload",
                "systemctl enable spiffe-helper.service", "systemctl reset-failed spiffe-helper.service",
                "systemctl restart spiffe-helper.service",
            ])
        // What went before it stays.
        #expect(after["needrestart/conf.d/50-strato.conf"] == HostSetupFiles.needrestart)

        setup.breakServices()
        let done = try await installer(setup).run(.everything)
        #expect(done.map(\.id) == ["alloy", "alloy-service", "spiffe-helper-config"])
        #expect(try await installer(setup).plan().changes.isEmpty)
    }

    @Test("A restart that an interrupted run left out is made up for")
    func interrupted() async throws {
        let setup = try upToDateHost()
        defer { setup.remove() }
        try setup.write(
            #"{"unfinishedRestarts": ["strato-alloy.service", "frr.service"]}"#, to: HostSetupRecord.path)
        let plan = try await installer(setup).plan()
        #expect(plan.changes.map(\.id) == ["restart-frr.service", "restart-strato-alloy.service"])
        #expect(plan.changes.map(\.needsOperator) == [true, false])
        _ = try await installer(setup).run(.everything)
        #expect(
            setup.commands.filter { $0.contains(" restart ") } == [
                "systemctl restart frr.service", "systemctl restart strato-alloy.service",
            ])
        #expect(HostSetupRecord.read(from: setup.host).unfinishedRestarts.isEmpty)
        #expect(try await installer(setup).plan().changes.isEmpty)
    }

    @Test("A move of the old Alloy that was interrupted goes on with the same config")
    func interruptedMove() async throws {
        let setup = try HostSetupTestHost()
        defer { setup.remove() }
        try setup.write("read so far", to: "/var/lib/alloy/positions")
        try setup.write(
            try setup.text(HostSetupPaths.oldAlloyConfig) + "// Added by hand.\n", to: HostSetupPaths.oldAlloyConfig)
        #expect(try setup.host.move(HostSetupPaths.oldAlloyData, to: HostSetupPaths.alloyData))
        // The next run knows the old Alloy by its unit.
        let planner = try await HostSetupPlanner.planner(for: setup.host, architecture: .x86_64)
        let steps = await (try #require(planner)).steps()
        let actions = try #require(steps.first { $0.change.id == "alloy-service" }).actions
        #expect(actions.last == .delete(HostSetupPaths.unit("alloy.service")))

        _ = try await installer(setup).run(.everything)
        #expect(try setup.text(HostSetupPaths.alloyConfig).contains("// Added by hand."))
        #expect(try setup.text("/var/lib/strato/alloy/positions") == "read so far")
        #expect(!setup.host.exists(HostSetupPaths.unit("alloy.service")))
        #expect(try await installer(setup).plan().changes.isEmpty)
    }

    @Test("Missing packages come first, and what they bring is set up after them")
    func packages() async throws {
        var setup = try upToDateHost()
        defer { setup.remove() }
        setup.packages.subtract(["swtpm"])
        try setup.write("bgpd=no\nbfdd=yes\nvrrpd=yes\n", to: HostSetupPaths.frrDaemons)
        let done = try await installer(setup).run(.everything)
        #expect(done.map(\.id) == ["packages", "frr-daemons"])
        #expect(
            setup.commands == [
                "apt-get -o DPkg::Lock::Timeout=300 -q install -y swtpm", "systemctl enable frr.service",
                "systemctl reset-failed frr.service", "systemctl restart frr.service",
            ])
        #expect(try setup.text(HostSetupPaths.frrDaemons) == "bgpd=yes\nbfdd=yes\nvrrpd=yes\n")
    }

    @Test("A download that fails after the packages were installed says what is done")
    func failsAfterPackages() async throws {
        var setup = try upToDateHost()
        defer { setup.remove() }
        setup.packages.subtract(["swtpm"])
        // The test's release doesn't match the checksum of the real one.
        setup.versions["/usr/local/bin/spiffe-helper"] = "0.10.0"
        await #expect {
            try await installer(setup).run(.everything)
        } throws: { error in
            #expect("\(error)".hasPrefix("Nothing else was changed, because"))
            return (error as? HostSetupInstaller.Interrupted)?.done.map(\.id) == ["packages"]
        }
        #expect(setup.commands == ["apt-get -o DPkg::Lock::Timeout=300 -q install -y swtpm"])
    }

    @Test("The SPIRE agent is replaced without restarting the agent, and goes back if it doesn't work")
    func spireAgent() async throws {
        var setup = try upToDateHost()
        defer { setup.remove() }
        setup.versions["/usr/local/bin/spire-agent"] = nil
        try installScript("#!/bin/sh\necho 1.15.2\n", at: setup.root + "/usr/local/bin/spire-agent")

        setup.breakServices("spire-agent.service")
        await #expect {
            try await installer(setup).run(.everything)
        } throws: { "\($0)".contains("spire-agent isn't healthy") }
        #expect(setup.commands.isEmpty)

        setup.breakServices()
        setup.fail("--job-mode=ignore-dependencies restart spire-agent.service")
        await #expect(throws: HostSetupInstaller.Failure.self) { try await installer(setup).run(.everything) }
        #expect(await setup.host.version(of: "/usr/local/bin/spire-agent") == "1.15.2")

        setup.fail()
        setup.forgetCommands()
        #expect(try await installer(setup).run(.everything).map(\.id) == ["spire-agent"])
        #expect(await setup.host.version(of: "/usr/local/bin/spire-agent") == "1.16.1")
        #expect(try setup.text("/usr/local/bin/spire-agent.prev") == "#!/bin/sh\necho 1.15.2\n")
        #expect(setup.commands.last == "systemctl --job-mode=ignore-dependencies restart spire-agent.service")
    }

    @Test("Only one setup runs at a time")
    func lock() async throws {
        let setup = try HostSetupTestHost()
        defer { setup.remove() }
        let lock = try #require(try HostSetupLock(host: setup.host))
        await #expect(throws: HostSetupInstaller.Failure.alreadyRunning) {
            try await installer(setup).run(.everything)
        }
        withExtendedLifetime(lock) {}
    }

    @Test("A host of another tool, and one without Strato's installer, stay as they are")
    func notStratos() async throws {
        let setup = try HostSetupTestHost()
        defer { setup.remove() }
        try setup.write("mode = external\n", to: HostSetupOptions.path)
        #expect(
            try await installer(setup).plan()
                == HostSetupReport(mode: "external", makesChanges: HostSetupInstaller.canChangeThisHost))
        await #expect(throws: HostSetupInstaller.Failure.external) { try await installer(setup).run(.everything) }
        try setup.delete(HostSetupOptions.path)
        try setup.delete(HostSetupPaths.agentConfig)
        await #expect(throws: HostSetupInstaller.Failure.notSetUp) { try await installer(setup).run(.everything) }
        #expect(!setup.host.exists(HostSetupPaths.state))
    }

    @Test("libvirt's own network goes at once only when no VM can use it")
    func defaultNetwork() async throws {
        var setup = try upToDateHost()
        defer { setup.remove() }
        setup.defaultNetwork = true
        setup.pausedDomains = "someone-elses\n"
        _ = try await installer(setup).run(.everything)
        #expect(setup.commands == ["virsh -c qemu:///system net-autostart --disable default"])
        setup.forgetCommands()
        setup.pausedDomains = "\n"
        _ = try await installer(setup).run(.everything)
        #expect(setup.commands.last == "virsh -c qemu:///system net-destroy default")
    }

    @Test("Telemetry that is gone comes back as the installer writes it")
    func newTelemetry() async throws {
        let setup = try upToDateHost()
        defer { setup.remove() }
        let old = try setup.text(HostSetupPaths.alloyConfig)
        for path in [HostSetupPaths.alloyConfig, HostSetupPaths.helperConfig, HostSetupPaths.agentDropIns] {
            try setup.delete(path)
        }
        #expect(try await installer(setup).run(.automatic).map(\.id) == ["spiffe-helper-config", "alloy-config"])
        let written = try setup.text(HostSetupPaths.alloyConfig)
        // Still for the same control plane and the same host.
        let ingest = try #require(old.firstMatch(of: #/url\s*=\s*"(https://[^/"]+)/#)).1
        #expect(written == HostSetupFiles.alloyConfig(ingest: String(ingest), agentName: "hv-01"))
        #expect(
            try setup.text("\(HostSetupPaths.agentDropIns)/50-telemetry.conf") == HostSetupFiles.agentTelemetryDropIn)
        let attributes = try FileManager.default.attributesOfItem(atPath: setup.root + HostSetupPaths.helperConfig)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    }

    @Test("libvirt's config keeps its comments, and one line for each setting")
    func libvirtConfig() async throws {
        let setup = try upToDateHost()
        defer { setup.remove() }
        try setup.write(
            "# user = \"qemu\"\nuser = \"me\"\nvnc_listen = \"::\"\nuser = \"libvirt-qemu\"\n",
            to: HostSetupPaths.qemuConfig)
        // A host without recorded choices keeps a config that isn't the installer's.
        #expect(try await installer(setup).plan().changes.isEmpty)
        try setup.write("libvirt_config = yes\ntelemetry = yes\nguest_identity = yes\n", to: HostSetupOptions.path)
        _ = try await installer(setup).run(.everything)
        let written = try setup.text(HostSetupPaths.qemuConfig)
        #expect(
            written
                == "# user = \"qemu\"\nuser = \"root\"\nvnc_listen = \"::\"\ngroup = \"root\"\ndynamic_ownership = 1\n")
        #expect(setup.commands == ["systemctl try-restart virtqemud.service"])
    }

    @Test("Settings are added to their section, and outdated ones replaced")
    func addingSettings() {
        let text =
            "[Unit]\nAfter=a.service\n\n[Service]\nExecStart=/bin/a \\\n  b\n# The end\n\n[Install]\nWantedBy=x\n"
        let result = HostSettingsText.adding(
            [
                .init(section: "Unit", key: "After", value: "b.service"),
                .init(section: "Service", key: "Restart", value: "always"),
                .init(section: "New", key: "A", value: "1"),
            ], to: text)
        #expect(
            result
                == "[Unit]\nAfter=a.service\nAfter=b.service\n\n[Service]\nExecStart=/bin/a \\\n  b\n# The end\n"
                + "Restart=always\n\n[Install]\nWantedBy=x\n\n[New]\nA=1\n")
        #expect(
            HostSettingsText.adding(
                [.init(section: "", key: "dir", value: "\"/new\"")], to: "# x\ndir = \"/old\"\nz = 1",
                separator: " = ", outdated: ["dir": ["\"/old\""]]) == "# x\ndir = \"/new\"\nz = 1\n")
    }
}

@Suite("A host's plan as text")
struct HostSetupPlanTextTests {
    @Test("Each step says what it interrupts and what is in its way")
    func plan() {
        let changes = [
            HostSetupChange(id: "coredns", summary: "Update CoreDNS."),
            HostSetupChange(
                id: "frr-version", summary: "Update FRR.", interrupts: "BGP.", needsOperator: true,
                conflict: "It isn't Strato's."),
        ]
        let text = """
            2 changes would bring this host up to date:

            1. Update CoreDNS.
               Interrupts: nothing.
            2. Update FRR.
               Interrupts: BGP.
               In the way: It isn't Strato's.
            """
        let plan = HostSetupReport(mode: "managed", changes: changes)
        #expect(HostSetupPlanText(plan, saysAgentRestart: false).description == text)
        #expect(HostSetupPlanText(plan).description == text + "\n\n" + HostSetupPlanText.agentRestart)
        #expect(HostSetupPlanText(HostSetupReport(mode: "managed")).description == "This host is up to date.")
        #expect(
            HostSetupPlanText(HostSetupReport(mode: "external")).description
                .hasPrefix("Another tool sets this host up (mode = external in /etc/strato/host-setup.conf)"))
    }
}
