import Foundation
import StratoShared
import Testing

@testable import StratoAgentCore

@Suite("What setting a host up again would change")
struct HostSetupPlannerTests {
    private func report(_ setup: HostSetupTestHost) async throws -> HostSetupReport {
        try #require(await HostSetupPlanner.report(on: setup.host, architecture: .x86_64))
    }

    private func upToDateHost() throws -> HostSetupTestHost {
        var setup = try HostSetupTestHost()
        try setup.bringUpToDate()
        return setup
    }

    @Test("A host that today's installer set up is up to date")
    func upToDate() async throws {
        let setup = try upToDateHost()
        defer { setup.remove() }
        try setup.write("telemetry = yes\napplied_version = v0.1.7\n", to: HostSetupOptions.path)
        #expect(try await report(setup) == HostSetupReport(mode: "managed", appliedVersion: "v0.1.7"))
    }

    @Test("A host from an older release is behind, and not broken")
    func olderRelease() async throws {
        let setup = try HostSetupTestHost()
        defer { setup.remove() }
        let report = try await report(setup)
        #expect(report.optionalProblem == nil)
        #expect(report.optionalAppliedVersion == nil)
        #expect(
            report.changes.map(\.id) == [
                "service-protection", "apparmor", "strato-agent.service", "alloy", "alloy-service",
                "spiffe-helper-config",
            ])
        // All of it can happen without anyone noticing on a VM.
        #expect(report.changes.allSatisfy { !$0.needsOperator })
        #expect(
            report.changes.first { $0.id == "strato-agent.service" }?.summary
                == "Add LimitNOFILE=8192:524288 to /etc/systemd/system/strato-agent.service.")
        #expect(report.changes.first { $0.id == "alloy" }?.summary == "Install Grafana Alloy 1.17.1.")
    }

    @Test("What the first run left out isn't missing")
    func leftOut() async throws {
        let setup = try upToDateHost()
        defer { setup.remove() }
        for path in [
            HostSetupPaths.unit("strato-alloy.service"), HostSetupPaths.unit("spiffe-helper.service"),
            HostSetupPaths.helperConfig, HostSetupPaths.alloyConfig, HostSetupPaths.unattendedUpgrades,
            HostSetupPaths.localAppArmorAbstraction, "/etc/frr/daemons",
        ] { try setup.delete(path) }
        try setup.write("", to: HostSetupPaths.qemuConfig)
        try setup.replace(#"network_mode = "ovn""#, with: #"network_mode = "user""#, in: HostSetupPaths.agentConfig)
        try setup.write("packages = no\nlibvirt_config = no\ntelemetry = no\n", to: HostSetupOptions.path)
        var bare = setup
        bare.packages = []
        bare.versions = ["/usr/local/bin/spire-agent": "1.16.1"]
        #expect(try await report(bare).changes.isEmpty)
    }

    @Test("Updates of what other VMs or sites depend on wait for an operator")
    func operatorSteps() async throws {
        var setup = try upToDateHost()
        defer { setup.remove() }
        setup.packages.subtract(["swtpm", "frr"])
        setup.versions["/usr/local/bin/spire-agent"] = "1.15.2"
        setup.enabledSockets = []
        setup.defaultNetwork = true
        try setup.write("bgpd=no\nbfdd=yes\n", to: "/etc/frr/daemons")
        try setup.replace("dynamic_ownership = 1\n", with: "dynamic_ownership = 0\n", in: HostSetupPaths.qemuConfig)
        let changes = try await report(setup).changes
        #expect(
            changes.map(\.id) == [
                "packages", "libvirt-config", "libvirt-socket", "libvirt-default-network", "frr-daemons",
                "spire-agent",
            ])
        #expect(changes.allSatisfy { $0.needsOperator })
        #expect(changes[0].summary.hasPrefix("Install 2 packages: "))
        // Only for what these packages bring.
        #expect(Set(changes[0].clears) == ["swtpm/swtpm", "frr/zebra", "frr/vtysh"])
        #expect(changes[5].clears.contains("spire-agent/spire-agent"))
        #expect(changes[1].summary == "Set dynamic_ownership = 1 in /etc/libvirt/qemu.conf and restart libvirt.")
        #expect(changes[5].summary == "Update the SPIRE agent from 1.15.2 to 1.16.1.")
    }

    @Test("A SPIRE unit that is gone waits for an operator, because its service may still run")
    func missingSPIREUnit() async throws {
        let setup = try upToDateHost()
        defer { setup.remove() }
        try setup.write("systemd = yes\n", to: HostSetupOptions.path)
        try setup.delete(HostSetupPaths.unit(HostSetupService.spire))
        let changes = try await report(setup).changes
        #expect(changes.map(\.id) == [HostSetupService.spire])
        #expect(changes[0].needsOperator)
        #expect(changes[0].interrupts == HostSetupService.interrupts(HostSetupService.spire))
    }

    @Test("A setting from a drop-in of a service counts as there")
    func dropIns() async throws {
        let setup = try HostSetupTestHost()
        defer { setup.remove() }
        func isBehind() async throws -> Bool {
            try await report(setup).changes.contains { $0.id == "strato-agent.service" }
        }
        let directory = "/etc/systemd/system/strato-agent.service.d"
        try setup.write("[Service]\nLimitNOFILE=8192:524288\n", to: directory + "/61-nofile.conf.off")
        #expect(try await isBehind())
        try setup.write("[Service]\nLimitNOFILE=8192:524288\n", to: directory + "/61-nofile.conf")
        #expect(try await !isBehind())
        // The same name in /etc hides the package's file.
        try setup.write("[Service]\nLimitNOFILE=1\n", to: "/usr/lib" + directory.dropFirst(4) + "/61-nofile.conf")
        try setup.write("", to: directory + "/61-nofile.conf")
        #expect(try await isBehind())
    }

    @Test("A Ceph host needs Podman only if it has no Docker")
    func cephEngine() async throws {
        var setup = try upToDateHost()
        defer { setup.remove() }
        try setup.write("ceph_cluster = yes\n", to: HostSetupOptions.path)
        setup.packages.formUnion(["cephadm", "lvm2", "chrony", "openssh-server"])
        #expect(try await report(setup).changes.map(\.summary) == ["Install the package: podman."])
        try setup.write("", to: "/usr/bin/docker")
        #expect(try await report(setup).changes.isEmpty)
    }

    @Test("A newer program stays, and a version that the operator chose counts instead of the list's")
    func versions() async throws {
        var setup = try upToDateHost()
        defer { setup.remove() }
        setup.versions["/usr/local/bin/coredns"] = "CoreDNS-1.13.0"
        setup.versions[HostSetupPaths.alloy] = "alloy, version v1.16.0"
        setup.versions["/usr/local/bin/spiffe-helper"] = "0.10.0"
        try setup.write("alloy_version = v1.16.0\n", to: HostSetupOptions.path)
        #expect(
            try await report(setup).changes.map(\.summary) == ["Update spiffe-helper from 0.10.0 to 0.11.0."])
    }

    @Test("A version whose checksum isn't in the list needs an operator")
    func versionWithoutReviewedChecksum() async throws {
        let setup = try HostSetupTestHost()
        defer { setup.remove() }
        // The service can't start without the program, so it waits too.
        for (version, needsOperator) in [("v1.17.1", false), ("v1.18.0", true)] {
            try setup.write("telemetry = yes\nalloy_version = \(version)\n", to: HostSetupOptions.path)
            let changes = try await report(setup).changes
            for id in ["alloy", "alloy-service", "spiffe-helper-config"] {
                let change = try #require(changes.first { $0.id == id })
                #expect(change.needsOperator == needsOperator)
                #expect(change.optionalConflict == nil)
            }
        }
    }

    @Test("A host with sandboxes gets Firecracker, unless it has its own")
    func firecracker() async throws {
        var setup = try upToDateHost()
        defer { setup.remove() }
        try setup.write("telemetry = yes\nsandbox_guest = yes\n", to: HostSetupOptions.path)
        let change = try #require(try await report(setup).changes.first)
        #expect(change.id == "firecracker")
        // Nothing that runs is touched, so Strato may do it by itself.
        #expect(!change.needsOperator && change.optionalConflict == nil && change.optionalInterrupts == nil)
        #expect(change.summary.hasPrefix("Install Firecracker 1.19.0 for sandboxes."))

        for path in ["/usr/local/bin/firecracker", "/root/.local/bin/firecracker"] {
            try setup.write("", to: path)
            #expect(try await report(setup).changes.isEmpty)
            try setup.delete(path)
        }

        let config = try setup.text(HostSetupPaths.agentConfig)
        try setup.write("firecracker_binary_path = \"/opt/fc/firecracker\"\n" + config, to: HostSetupPaths.agentConfig)
        #expect(try await report(setup).changes.isEmpty)
        try setup.write(config, to: HostSetupPaths.agentConfig)

        // The jailer has to be there as well, in the same version.
        let directory = FirecrackerInstallations.directory(ofVersion: "1.19.0")
        setup.versions["\(directory)/firecracker"] = "Firecracker v1.19.0"
        #expect(try await report(setup).changes.map(\.id) == ["firecracker"])
        setup.versions["\(directory)/jailer"] = "Jailer v1.19.0"
        #expect(try await report(setup).changes.isEmpty)
    }

    @Test("Programs and guest files that belong to another user go back to root")
    func owners() async throws {
        var setup = try upToDateHost()
        defer { setup.remove() }
        let directory = FirecrackerInstallations.directory(ofVersion: "1.16.2")
        let files = [
            "/usr/local/bin/strato-agent", "\(directory)/firecracker", "\(directory)/jailer",
            "/usr/local/bin/strato-agent.prev", "/var/lib/strato/sandbox/guest/vmlinux",
        ]
        for file in files { try setup.write("", to: file) }
        #expect(try await report(setup).changes.isEmpty)

        for file in files { setup.owners[file] = 14_133_424 }
        // Something else put this one there.
        try FileManager.default.createSymbolicLink(
            atPath: setup.root + "/usr/local/bin/coredns", withDestinationPath: "/opt/coredns")
        setup.owners["/usr/local/bin/coredns"] = 1000
        let planner = try #require(
            try await HostSetupPlanner.planner(for: setup.host, architecture: .x86_64))
        let step = try #require(await planner.steps().first)
        #expect(step.change.id == "program-owners")
        #expect(
            step.change.summary
                == "Give these files back to root, because another user ID owns them: "
                + "firecracker, jailer, strato-agent, the sandbox guest image.")
        // VMs notice nothing, so Strato may do it by itself.
        #expect(!step.change.needsOperator && step.change.optionalInterrupts == nil)
        #expect(step.actions == [.run("/usr/bin/chown", ["root:root"] + files)])
    }

    @Test("CoreDNS from a path in the agent's config is the operator's")
    func ownCoreDNS() async throws {
        var setup = try upToDateHost()
        defer { setup.remove() }
        setup.versions["/usr/local/bin/coredns"] = nil
        #expect(try await report(setup).changes.map(\.id) == ["coredns"])
        try setup.write(
            try setup.text(HostSetupPaths.agentConfig) + "\n[resolver]\nenabled = true\n"
                + "coredns_binary_path = \"/opt/coredns/coredns\"\n", to: HostSetupPaths.agentConfig)
        #expect(try await report(setup).changes.isEmpty)
    }

    @Test("What an operator changed or added in a service stays, and only what is missing is reported")
    func editedUnit() async throws {
        let setup = try upToDateHost()
        defer { setup.remove() }
        let path = HostSetupPaths.unit(HostSetupPaths.agentUnit)
        try setup.replace("RestartSec=10", with: "RestartSec=3\nEnvironment=A=b", in: path)
        try setup.replace("After=network-online.target", with: "After=my.mount network-online.target", in: path)
        #expect(try await report(setup).changes.isEmpty)
        try setup.replace(" frr.service", with: "", in: path)
        try setup.replace("KillMode=process\n", with: "", in: path)
        #expect(
            try await report(setup).changes.map(\.summary) == [
                "Add After=frr.service, KillMode=process to \(path)."
            ])
    }

    @Test("FRR that an operator configured isn't Strato's to change")
    func ownFRR() async throws {
        let setup = try upToDateHost()
        defer { setup.remove() }
        try setup.write("bgpd=no\n", to: "/etc/frr/daemons")
        try setup.write("router ospf\n", to: "/etc/frr/frr.conf")
        #expect(try await report(setup).changes.isEmpty)
    }

    @Test("The agent's metrics are added to the installer's Alloy config, and not to an operator's")
    func agentMetrics() async throws {
        let setup = try upToDateHost()
        defer { setup.remove() }
        let config = try setup.text(HostSetupPaths.alloyConfig)
        let receiver = try #require(config.range(of: "otelcol.receiver.otlp"))
        let rest = try #require(config.range(of: "prometheus.remote_write \"strato\""))
        let earlier = config.replacingCharacters(in: receiver.lowerBound..<rest.lowerBound, with: "")
        try setup.write(earlier, to: HostSetupPaths.alloyConfig)
        #expect(try await report(setup).changes.map(\.id) == ["agent-metrics"])
        try setup.write(earlier + "\n// otelcol. is not for me\n", to: HostSetupPaths.alloyConfig)
        #expect(try await report(setup).changes.isEmpty)

        // The receiver is there, and nothing tells the agent about it.
        try setup.write(config, to: HostSetupPaths.alloyConfig)
        try setup.delete(HostSetupPaths.agentDropIns)
        #expect(try await report(setup).changes.map(\.id) == ["agent-metrics"])
        try setup.write(
            try setup.text(HostSetupPaths.agentConfig) + "\n[telemetry]\nmetrics = false\n",
            to: HostSetupPaths.agentConfig)
        #expect(try await report(setup).changes.isEmpty)
    }

    @Test("A host that another tool manages is left alone")
    func external() async throws {
        let setup = try HostSetupTestHost()
        defer { setup.remove() }
        try setup.write("mode = external\n", to: HostSetupOptions.path)
        #expect(try await report(setup) == HostSetupReport(mode: "external"))
    }

    @Test("What is in the way is part of the plan, and says who can clear it")
    func conflicts() async throws {
        var setup = try upToDateHost()
        defer { setup.remove() }
        setup.libvirtVersion = "10.0.0"
        setup.packages.remove("swtpm")
        setup.aptPlan = "Remv their-tpm [1.0]\nInst swtpm (0.10 Ubuntu:26.04 [amd64])\n"
        setup.versions["/usr/local/bin/spiffe-helper"] = "0.10.0"
        try setup.write("spiffe_helper_version = v0.10.9\n", to: HostSetupOptions.path)
        let changes = try await report(setup).changes
        let conflicts = Dictionary(uniqueKeysWithValues: changes.map { ($0.id, $0.conflict) })
        #expect(Set(conflicts.keys) == ["packages", "libvirt-version", "spiffe-helper"])
        #expect(conflicts["packages"]?.hasPrefix("apt would remove their-tpm for this.") == true)
        #expect(conflicts["libvirt-version"]?.hasPrefix("Strato doesn't replace the libvirt that a host has.") == true)
        #expect(conflicts["spiffe-helper"]?.contains("Strato has no checksum") == true)

        setup.aptPlan = nil
        #expect(try await report(setup).changes.first?.conflict.hasPrefix("apt can't install it.") == true)
        setup.aptPlan = "Inst libvirt-daemon-system [11.5.0] (11.6.0 Ubuntu:26.04 [amd64])\nInst swtpm (0.10 Ubuntu)\n"
        let packages = try #require(try await report(setup).changes.first)
        #expect(packages.optionalConflict == nil)
        #expect(packages.interrupts.hasPrefix("This also updates libvirt-daemon-system."))
    }

    @Test("A file that is a link belongs to what made the link")
    func linkedFile() async throws {
        let setup = try upToDateHost()
        defer { setup.remove() }
        let config = setup.root + HostSetupPaths.qemuConfig
        try setup.replace("dynamic_ownership = 1\n", with: "", in: HostSetupPaths.qemuConfig)
        try FileManager.default.moveItem(atPath: config, toPath: config + ".managed")
        try FileManager.default.createSymbolicLink(atPath: config, withDestinationPath: config + ".managed")
        let changes = try await report(setup).changes
        #expect(changes.map(\.id) == ["libvirt-config"])
        #expect(changes[0].conflict.hasPrefix("/etc/libvirt/qemu.conf is a link"))
    }

    @Test("An installation that never finished is a problem, and not a list of changes")
    func unfinishedInstallation() async throws {
        let setup = try upToDateHost()
        defer { setup.remove() }
        try setup.write("telemetry = yes\n", to: HostSetupOptions.path)
        try setup.delete(HostSetupPaths.spireConfig)
        let report = try await report(setup)
        #expect(report.changes.isEmpty)
        #expect(report.problem.hasPrefix("/etc/spire/agent.conf is missing."))
    }

    @Test("Choices that can't be read are a problem that says where, and not a list of changes")
    func unreadableOptions() async throws {
        let setup = try HostSetupTestHost()
        defer { setup.remove() }
        try setup.write("telemetry = maybe\n", to: HostSetupOptions.path)
        let report = try await report(setup)
        #expect(report.changes.isEmpty)
        #expect(report.problem == "telemetry in /etc/strato/host-setup.conf must be yes or no, and is \"maybe\"")
    }
}
