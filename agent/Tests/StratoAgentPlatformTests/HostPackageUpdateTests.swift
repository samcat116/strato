import Foundation
import NIOConcurrencyHelpers
import StratoAgentTestSupport
import StratoShared
import Testing

@testable import StratoAgentCore

/// Newer packages of Open vSwitch, OVN and FRR, which Ubuntu's automatic updates
/// leave to an operator.
@Suite("Updating the packages that VMs' networks depend on")
struct HostPackageUpdateTests {
    /// A host that is set up and has these packages, with stand-ins for apt and
    /// for the services.
    private struct PackageHost {
        let setup: HostSetupTestHost
        private let state = NIOLockedValueBox(State())

        struct State {
            var packages = [
                "openvswitch-switch": ["3.7.1-2"], "openvswitch-common": ["3.7.1-2"],
                "ovn-host": ["26.03.0-2"], "ovn-common": ["26.03.0-2"],
                "frr": ["10.5.1-1ubuntu4"], "frr-pythontools": ["10.5.1-1ubuntu4"],
            ]
            var archive = "resolute-security"
            var held = ""
            /// Lines that `apt-get --simulate` prints besides the updates.
            var alsoPlanned = ""
            var isPhased = false
            var commands: [String] = []
            var failing: [String] = []
            var isConnected = true
            /// How often OVN says after its update that it isn't connected yet.
            var checksWhileConnecting = 0
            /// FRR's state of its only BGP session.
            var session = "Established"
            var sessionAfterRestart = "Established"
            /// Set while apt installs FRR's update.
            var sessionAfterUpdate: String?
            /// What a restart leads to once the old version is back.
            var sessionAfterGoingBack = "Established"
            /// Whether the host can get the lists of Strato's package source.
            var reachesSource = true
            /// Whether Open vSwitch was kept from restarting while apt ran.
            var policies: [Bool] = []
        }

        init(missing package: String? = nil) throws {
            var setup = try HostSetupTestHost()
            if let package { setup.packages.remove(package) }
            try setup.bringUpToDate()
            setup.aptPlan = nil
            self.setup = setup
            try setup.write("applied_version = v0.1.7\n", to: HostSetupOptions.path)
            for service in HostNetworkService.all { try start(service) }
        }

        func change(_ change: (inout State) -> Void) { state.withLockedValue { change(&$0) } }
        var commands: [String] { state.withLockedValue { $0.commands } }
        var policies: [Bool] { state.withLockedValue { $0.policies } }
        func forgetPolicies() { change { $0.policies = [] } }

        /// Makes newer packages available.
        func offer(_ packages: [String: String]) {
            change { for (name, version) in packages { $0.packages[name, default: []].append(version) } }
        }

        func start(_ service: HostNetworkService) throws { try link(service, suffix: "") }
        func replaceProgram(_ service: HostNetworkService) throws { try link(service, suffix: " (deleted)") }
        func stop(_ service: HostNetworkService) throws { for file in service.pidFiles { try setup.delete(file) } }

        private func link(_ service: HostNetworkService, suffix: String) throws {
            for file in service.pidFiles {
                let name = ((file as NSString).lastPathComponent as NSString).deletingPathExtension
                try setup.write("\(name)\n", to: file)
                let process = "\(setup.root)/proc/\(name)"
                try FileManager.default.createDirectory(atPath: process, withIntermediateDirectories: true)
                try? FileManager.default.removeItem(atPath: process + "/exe")
                try FileManager.default.createSymbolicLink(
                    atPath: process + "/exe", withDestinationPath: "/usr/sbin/\(name)\(suffix)")
            }
        }

        var host: HostSetupHost {
            var host = setup.host
            let (output, run) = (host.output, host.run)
            host.output = { executable, arguments in
                if let text = self.output(executable, arguments) { return text }
                return await output(executable, arguments)
            }
            host.run = { executable, arguments in
                let command = ([(executable as NSString).lastPathComponent] + arguments).joined(separator: " ")
                let fails = state.withLockedValue { state in
                    state.commands.append(command)
                    return state.failing.contains(where: command.contains)
                }
                if executable == "/usr/bin/env" { try update(arguments, fails: fails) }
                if fails { throw HostCommandFailure(command: command, output: "it doesn't work") }
                if command == "apt-get -q update", setup.host.exists(HostSetupPaths.packageSource) {
                    guard state.withLockedValue({ $0.reachesSource }) else {
                        throw HostCommandFailure(command: command, output: "no connection")
                    }
                    offer(HostPackageSource.versions.filter { $0.key != "ovn-central" })
                }
                if command == "systemctl restart frr.service" {
                    state.withLockedValue { $0.session = $0.sessionAfterRestart }
                }
                for service in HostNetworkService.all
                where command == "systemctl restart \(service.unit)" || command == "systemctl reload \(service.unit)" {
                    try start(service)
                }
                try await run(executable, arguments)
            }
            return host
        }

        private func output(_ executable: String, _ arguments: [String]) -> String? {
            state.withLockedValue { state in
                switch executable {
                case "/usr/bin/apt-cache":
                    return arguments.dropFirst().compactMap { name in
                        state.packages[name].map { Self.policy(name, versions: $0, archive: state.archive) }
                    }.joined()
                case "/usr/bin/apt-mark": return state.held
                case "/usr/bin/dpkg":
                    return arguments[1].compare(arguments[3], options: .numeric) == .orderedAscending ? "" : nil
                case "/usr/bin/dpkg-query":
                    guard arguments.contains(where: { $0.contains("${Version}") }) else { return nil }
                    return arguments.compactMap { name in state.packages[name].map { "\(name)\t\($0[0])\n" } }.joined()
                case FRRHost.vtysh:
                    guard !state.session.isEmpty else { return nil }
                    return "% A warning\n"
                        + #"{"default":{"ipv4Unicast":{"peers":{"10.9.0.1":{"state":"\#(state.session)"}}}}}"# + "\n"
                case "/usr/bin/apt-get":
                    guard !state.isPhased else { return "" }
                    guard !state.failing.contains("--simulate") else { return nil }
                    return state.packages.filter { $0.value.count > 1 && arguments.contains($0.key) }
                        .map { "Inst \($0.key) [\($0.value[0])] (\($0.value[1]) Ubuntu:26.04 [amd64])\n" }.joined()
                        + state.alsoPlanned
                case "/usr/bin/ovn-appctl":
                    if !state.policies.isEmpty, state.checksWhileConnecting > 0 {
                        state.checksWhileConnecting -= 1
                        return "not connected\n"
                    }
                    return state.isConnected ? "connected\n" : "not connected\n"
                case "/usr/bin/ovs-appctl": return "ovs-vswitchd (Open vSwitch) 3.7.1\n"
                default: return nil
                }
            }
        }

        /// As apt prints it.
        private static func policy(_ name: String, versions: [String], archive: String) -> String {
            var text = "\(name):\n  Installed: \(versions[0])\n  Candidate: \(versions.last!)\n  Version table:\n"
            for version in versions.dropFirst().reversed() {
                text +=
                    "     \(version) 500\n"
                    + "        500 http://archive.ubuntu.com/ubuntu \(archive)/main amd64 Packages\n"
            }
            return text + " *** \(versions[0]) 500\n"
                + "        500 http://archive.ubuntu.com/ubuntu resolute/main amd64 Packages\n"
                + "        100 /var/lib/dpkg/status\n"
        }

        /// What apt does to the packages and, through their scripts, to the services.
        private func update(_ arguments: [String], fails: Bool) throws {
            guard !arguments.contains("--download-only") else { return }
            let policy = setup.host.text(HostSetupPaths.servicePolicy) == HostSetupFiles.servicePolicy
            let isDowngrade = arguments.contains("--allow-downgrades")
            change { state in
                state.policies.append(policy)
                if isDowngrade { state.sessionAfterRestart = state.sessionAfterGoingBack }
                guard !fails, !isDowngrade else { return }
                if let session = state.sessionAfterUpdate { state.session = session }
                for name in arguments {
                    if let newest = state.packages[name]?.last { state.packages[name] = [newest] }
                }
            }
            guard !fails else { return }
            for service in HostNetworkService.all
            where service.entry.packages.contains(where: { package in
                arguments.contains { $0 == package.name || $0.hasPrefix(package.name + "=") }
            }) {
                if service.unit == HostSetupService.ovn { try start(service) } else { try replaceProgram(service) }
            }
        }

        func plan() async throws -> HostSetupReport { try await installer.plan() }

        var installer: HostSetupInstaller {
            HostSetupInstaller(
                host: host, architecture: .x86_64, version: "v0.1.8", pollInterval: .milliseconds(1), log: { _ in })
        }
    }

    private static let apt =
        "env NEEDRESTART_SUSPEND=1 STRATO_HOST_SETUP=1 /usr/bin/apt-get -o DPkg::Lock::Timeout=300 "
        + "-o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold -q install -y "

    @Test("apt's list says what is newer, and whether a security update is in between")
    func readingPolicy() {
        let policy = """
            frr:
              Installed: 10.5.1-1ubuntu4
              Candidate: 10.5.1-1ubuntu4.2
              Version table:
                 10.5.1-1ubuntu4.2 500 (phased 10%)
                    500 http://archive.ubuntu.com/ubuntu resolute-updates/main amd64 Packages
                 10.5.1-1ubuntu4.1 500
                    500 http://security.ubuntu.com/ubuntu resolute-security/main amd64 Packages
             *** 10.5.1-1ubuntu4 500
                    500 http://archive.ubuntu.com/ubuntu resolute/main amd64 Packages
                    100 /var/lib/dpkg/status
            openvswitch-switch:
              Installed: 3.7.1-2
              Candidate: 3.7.1-2
              Version table:
                 3.8.0-1 100
                    100 http://archive.ubuntu.com/ubuntu resolute-backports/main amd64 Packages
             *** 3.7.1-2 500
                    500 http://security.ubuntu.com/ubuntu resolute-security/main amd64 Packages
                    100 /var/lib/dpkg/status
            ovn-common:
              Installed: 26.03.0-2
              Candidate: 26.03.1-1
              Version table:
                 26.09.0-1 100
                    100 http://security.ubuntu.com/ubuntu another-security/main amd64 Packages
                 26.03.1-1 500
                    500 http://archive.ubuntu.com/ubuntu resolute-updates/main amd64 Packages
             *** 26.03.0-2 100
                    100 /var/lib/dpkg/status
            ovn-host:
              Installed: (none)
              Candidate: 26.03.1-1
              Version table:
                 26.03.1-1 500
                    500 http://archive.ubuntu.com/ubuntu resolute-security/main amd64 Packages

            """
        #expect(
            HostSetupHost.packageUpdates(in: policy) == [
                .init(
                    name: "frr", installed: "10.5.1-1ubuntu4", available: "10.5.1-1ubuntu4.2", fixesSecurity: true),
                .init(name: "ovn-common", installed: "26.03.0-2", available: "26.03.1-1", fixesSecurity: false),
            ])
    }

    @Test("Each update waits for an operator, and says what it interrupts and whether it is about security")
    func plan() async throws {
        let packages = try PackageHost()
        defer { packages.setup.remove() }
        #expect(try await packages.plan().changes.isEmpty)
        packages.offer(["openvswitch-switch": "3.7.1-3", "openvswitch-common": "3.7.1-3", "ovn-common": "26.03.3-0"])
        packages.offer(["ovn-host": "26.03.3-0", "frr": "10.5.1-1ubuntu4.1"])

        let changes = try await packages.plan().changes
        #expect(changes.map(\.id) == ["ovs-update", "ovn-host-update", "frr-update"])
        #expect(changes.allSatisfy { $0.needsOperator && $0.updatesPackages && $0.fixesSecurity })
        #expect(changes[2].summary == "Install a security update of FRR: 10.5.1-1ubuntu4 to 10.5.1-1ubuntu4.1.")
        #expect(changes[0].interrupts.hasPrefix("The network of this host's VMs stops for about a second."))
        #expect(changes[1].interrupts.hasSuffix("Update the site's central OVN service only after all of its hosts."))
        #expect(changes.allSatisfy { $0.optionalConflict == nil })

        packages.change {
            $0.archive = "resolute-updates"
            $0.alsoPlanned = "Inst ovn-central [26.03.0-2] (26.03.3-0 Ubuntu:26.04 [amd64])\n"
        }
        let ordinary = try await packages.plan().changes
        #expect(ordinary.allSatisfy { !$0.fixesSecurity })
        #expect(ordinary[0].summary == "Update Open vSwitch: 3.7.1-2 to 3.7.1-3.")
        #expect(ordinary[1].interrupts.contains("so update the site's other hosts first."))
    }

    private static let fromStrato = HostPackageSource.versions["ovn-host"] ?? ""

    private func hostWithSource(release: String = "resolute") throws -> PackageHost {
        let packages = try PackageHost()
        try packages.setup.write("ID=ubuntu\nVERSION_CODENAME=\(release)\n", to: "/etc/os-release")
        return packages
    }

    @Test("A host gets Strato's package source by itself, and an operator the update from it in the same plan")
    func packageSource() async throws {
        let packages = try hostWithSource()
        defer { packages.setup.remove() }
        packages.change { $0.archive = "host-packages-1" }
        // apt doesn't know the source yet.
        let changes = try await packages.plan().changes
        #expect(changes.map(\.id) == ["package-source", "ovn-host-update"])
        #expect(changes.map(\.needsOperator) == [false, true])
        #expect(
            changes[1].summary == "Update OVN: 26.03.0-2 to \(Self.fromStrato), from Strato's package source.")

        #expect(try await packages.installer.run(.automatic).map(\.id) == ["package-source"])
        #expect(packages.commands == ["apt-get -q update"])
        #expect(try packages.setup.text(HostSetupPaths.packageSource) == HostPackageSource.sources)
        #expect(try packages.setup.text(HostSetupPaths.packagePreferences) == HostPackageSource.preferences)
        #expect(try await packages.plan().changes.map(\.summary) == [changes[1].summary])
        #expect(try await packages.installer.run(.everything).map(\.id) == ["ovn-host-update"])
        #expect(try await packages.plan().changes.isEmpty)
    }

    @Test("One run of an operator adds the source and installs the update from it")
    func packageSourceAndUpdate() async throws {
        let packages = try hostWithSource()
        defer { packages.setup.remove() }
        #expect(
            try await packages.installer.run(.everything).map(\.id) == ["package-source", "ovn-host-update"])
        #expect(
            packages.commands == [
                "apt-get -q update", Self.apt + "--only-upgrade --download-only ovn-host ovn-common",
                Self.apt + "--only-upgrade ovn-host ovn-common",
            ])
    }

    @Test("An update from Strato's source in place of Ubuntu's security update is one too")
    func packageSourceFixesSecurity() async throws {
        let packages = try hostWithSource()
        defer { packages.setup.remove() }
        packages.offer(["ovn-host": "26.03.1-0", "ovn-common": "26.03.1-0"])
        let change = try #require(try await packages.plan().changes.last)
        #expect(change.fixesSecurity)
        #expect(
            change.summary
                == "Install a security update of OVN: 26.03.0-2 to \(Self.fromStrato), from Strato's package source.")
    }

    @Test("Where the central service runs, the plan says that a missing OVN package updates it too")
    func missingPackage() async throws {
        let packages = try PackageHost(missing: "ovn-host")
        defer { packages.setup.remove() }
        try packages.setup.write("VERSION_CODENAME=resolute\n", to: "/etc/os-release")
        packages.change { ($0.packages["ovn-host"], $0.packages["ovn-central"]) = (nil, ["26.03.0-2"]) }
        let change = try #require(try await packages.plan().changes.first { $0.id == "packages" })
        #expect(change.needsOperator)
        #expect(change.interrupts.hasPrefix("This also updates ovn-central, ovn-common."))
    }

    @Test("Without a connection to the source, Strato goes on and an operator's update fails before it starts")
    func unreachableSource() async throws {
        let packages = try hostWithSource()
        defer { packages.setup.remove() }
        packages.change { $0.reachesSource = false }
        #expect(try await packages.installer.run(.automatic).map(\.id) == ["package-source"])
        #expect(try await packages.plan().changes.map(\.id) == ["ovn-host-update"])

        // apt refuses a version that it doesn't know.
        let wanted = "ovn-host=\(Self.fromStrato) ovn-common=\(Self.fromStrato)"
        packages.change { $0.failing = ["--download-only \(wanted)"] }
        let error = await #expect(throws: HostSetupInstaller.Failure.self) {
            try await packages.installer.run(.everything)
        }
        #expect(error?.description.hasPrefix("Nothing was changed.") == true)
        #expect(packages.policies.isEmpty)
    }

    @Test("A newer version from Ubuntu wins, and other Ubuntu releases and unmanaged packages get no source")
    func packageSourceIsNotUsed() async throws {
        let newer = try hostWithSource()
        defer { newer.setup.remove() }
        newer.offer(["ovn-host": "26.03.4-0ubuntu0.26.04.1", "ovn-common": "26.03.4-0ubuntu0.26.04.1"])
        #expect(
            try await newer.plan().changes.last?.summary
                == "Install a security update of OVN: 26.03.0-2 to 26.03.4-0ubuntu0.26.04.1.")

        let later = try hostWithSource(release: "stonking")
        defer { later.setup.remove() }
        #expect(try await later.plan().changes.isEmpty)

        let unmanaged = try hostWithSource()
        defer { unmanaged.setup.remove() }
        try unmanaged.setup.write("packages = no\n", to: HostSetupOptions.path)
        #expect(try await unmanaged.plan().changes.isEmpty)
    }

    @Test("A version of Strato's source that apt knows and wouldn't install stays without a word")
    func pinnedByOperator() {
        let policy = """
            ovn-host:
              Installed: 26.03.0-2
              Candidate: 26.03.0-2
              Version table:
                 26.03.3-0ubuntu0.26.04.1 -1
                     -1 https://github.com/samcat116/strato/releases/download host-packages-1/ Packages
             *** 26.03.0-2 500
                    500 http://archive.ubuntu.com/ubuntu resolute/main amd64 Packages
                    100 /var/lib/dpkg/status
            ovn-central:
              Installed: (none)
              Candidate: 26.03.0-2
              Version table:
                 26.03.0-2 500
                    500 http://archive.ubuntu.com/ubuntu resolute/main amd64 Packages

            """
        #expect(
            HostPackagePolicy.read(policy) == [
                "ovn-host": .init(installed: "26.03.0-2", versions: ["26.03.0-2", "26.03.3-0ubuntu0.26.04.1"]),
                "ovn-central": .init(installed: nil, versions: ["26.03.0-2"]),
            ])
    }

    @Test("Packages that somebody holds back, or that Ubuntu hands out slowly, stay without a word")
    func heldBack() async throws {
        let packages = try PackageHost()
        defer { packages.setup.remove() }
        packages.offer(["openvswitch-common": "3.7.1-3", "frr": "10.5.1-1ubuntu4.1"])
        packages.change { $0.held = "openvswitch-common\nfrr:amd64\n" }
        #expect(try await packages.plan().changes.isEmpty)
        packages.change { ($0.held, $0.isPhased) = ("", true) }
        #expect(try await packages.plan().changes.isEmpty)
        try packages.setup.write("packages = no\n", to: HostSetupOptions.path)
        packages.change { $0.isPhased = false }
        #expect(try await packages.plan().changes.isEmpty)
    }

    @Test("An update that apt refuses, or that removes something, is in the way of a run")
    func conflicts() async throws {
        let packages = try PackageHost()
        defer { packages.setup.remove() }
        packages.offer(["frr": "10.5.1-1ubuntu4.1"])
        packages.change { $0.alsoPlanned = "Remv bird2 [2.17]\n" }
        #expect(
            try await packages.plan().changes.first?.conflict
                == "apt would remove bird2 for this. If this host can do without, install the packages yourself.")
        packages.change { $0.failing = ["--simulate"] }
        #expect(
            try await packages.plan().changes.first?.conflict
                == "apt can't install it. To see why, run: sudo apt-get install --simulate --only-upgrade frr")
        await #expect(throws: HostSetupInstaller.Failure.self) { try await packages.installer.run(.everything) }
        #expect(packages.commands.isEmpty)
    }

    @Test("All three are updated one after the other, and each one runs its new version afterwards")
    func updating() async throws {
        let packages = try PackageHost()
        defer { packages.setup.remove() }
        packages.offer(["openvswitch-switch": "3.7.1-3", "openvswitch-common": "3.7.1-3"])
        packages.offer(["ovn-host": "26.03.3-0", "ovn-common": "26.03.3-0", "frr": "10.5.1-1ubuntu4.1"])
        #expect(try await packages.installer.run(.automatic).isEmpty)
        #expect(packages.commands.isEmpty)

        let done = try await packages.installer.run(.everything)
        #expect(done.map(\.id) == ["ovs-update", "ovn-host-update", "frr-update"])
        #expect(
            packages.commands == [
                Self.apt + "--only-upgrade --download-only openvswitch-switch openvswitch-common",
                Self.apt + "--only-upgrade --download-only ovn-host ovn-common",
                Self.apt + "--only-upgrade --download-only frr",
                Self.apt + "--only-upgrade openvswitch-switch openvswitch-common",
                "systemctl reload openvswitch-switch.service",
                "ovs-vsctl --timeout=10 --if-exists remove Open_vSwitch . other_config flow-restore-wait",
                // Its package restarts OVN by itself.
                Self.apt + "--only-upgrade ovn-host ovn-common",
                Self.apt + "--only-upgrade frr",
                "systemctl enable frr.service", "systemctl reset-failed frr.service", "systemctl restart frr.service",
            ])
        // Only Open vSwitch is kept from restarting, and only while it is updated.
        #expect(packages.policies == [true, false, false])
        #expect(!packages.setup.host.exists(HostSetupPaths.servicePolicy))
        #expect(try await packages.plan().changes.isEmpty)
    }

    @Test(
        "OVN gets time to connect after its package restarted it, before Strato restarts it again",
        arguments: [(checks: 3, restarts: false), (checks: 31, restarts: true)])
    func slowConnection(checks: Int, restarts: Bool) async throws {
        let packages = try PackageHost()
        defer { packages.setup.remove() }
        packages.offer(["ovn-host": "26.03.3-0"])
        packages.change { $0.checksWhileConnecting = checks }
        #expect(try await packages.installer.run(.everything).map(\.id) == ["ovn-host-update"])
        #expect(packages.commands.contains("systemctl restart ovn-controller.service") == restarts)
    }

    @Test("A service that still runs the version from before its last update is restarted")
    func oldProgram() async throws {
        let packages = try PackageHost()
        defer { packages.setup.remove() }
        try packages.replaceProgram(.frr)
        try packages.replaceProgram(.ovn)
        let changes = try await packages.plan().changes
        #expect(changes.map(\.id) == ["restart-ovn-controller.service", "restart-frr.service"])
        #expect(changes.last?.summary == "Restart FRR, which still runs the version from before its last update.")
        #expect(changes.allSatisfy { $0.needsOperator && $0.updatesPackages && !$0.fixesSecurity })
        _ = try await packages.installer.run(.everything)
        #expect(packages.commands.contains("systemctl restart ovn-controller.service"))
        #expect(try await packages.plan().changes.isEmpty)
    }

    @Test("A service that is stopped is updated and stays stopped")
    func stopped() async throws {
        let packages = try PackageHost()
        defer { packages.setup.remove() }
        try packages.stop(.frr)
        packages.offer(["frr": "10.5.1-1ubuntu4.1"])
        _ = try await packages.installer.run(.everything)
        #expect(!packages.commands.contains("systemctl restart frr.service"))
    }

    @Test("A waiting package doesn't keep the host from having this release's setup")
    func appliedVersion() async throws {
        let packages = try PackageHost()
        defer { packages.setup.remove() }
        packages.offer(["frr": "10.5.1-1ubuntu4.1"])
        _ = try await packages.installer.run(.automatic)
        #expect(try await packages.plan().appliedVersion == "v0.1.8")
    }

    @Test("A failed download changes nothing")
    func failedDownload() async throws {
        let packages = try PackageHost()
        defer { packages.setup.remove() }
        packages.offer(["openvswitch-switch": "3.7.1-3", "frr": "10.5.1-1ubuntu4.1"])
        packages.change { $0.failing = ["--download-only frr"] }
        let error = await #expect(throws: HostSetupInstaller.Failure.self) {
            try await packages.installer.run(.everything)
        }
        #expect(error?.description.hasPrefix("Nothing was changed. `env") == true)
        #expect(packages.policies.isEmpty)
    }

    @Test("OVN isn't updated while it has lost its database")
    func notConnected() async throws {
        let packages = try PackageHost()
        defer { packages.setup.remove() }
        packages.offer(["ovn-host": "26.03.3-0"])
        packages.change { $0.isConnected = false }
        let error = await #expect(throws: HostSetupInstaller.Failure.self) {
            try await packages.installer.run(.everything)
        }
        #expect(error?.description.contains("isn't connected to the site's OVN database") == true)
        #expect(packages.policies.isEmpty)
    }

    @Test("An update that fails goes back to the versions from before, with all that came along")
    func rollBack() async throws {
        let packages = try PackageHost()
        defer { packages.setup.remove() }
        packages.offer(["openvswitch-switch": "3.7.1-3", "openvswitch-common": "3.7.1-3"])
        packages.offer(["python3-openvswitch": "3.7.1-2"])
        packages.offer(["python3-openvswitch": "3.7.1-3"])
        packages.change {
            $0.alsoPlanned = "Inst python3-openvswitch [3.7.1-2] (3.7.1-3 Ubuntu:26.04 [all])\n"
            $0.failing = ["--only-upgrade openvswitch-switch"]
        }
        let error = await #expect(throws: HostSetupInstaller.Failure.self) {
            try await packages.installer.run(.everything)
        }
        guard case .failed(_, _, let wasUndone) = error else {
            Issue.record("\(String(describing: error))")
            return
        }
        #expect(wasUndone)
        #expect(
            packages.commands.contains(
                Self.apt + "--allow-downgrades openvswitch-switch=3.7.1-2 openvswitch-common=3.7.1-2 "
                    + "python3-openvswitch=3.7.1-2"))
        #expect(!packages.setup.host.exists(HostSetupPaths.servicePolicy))
        // The way back doesn't restart Open vSwitch in the rough way either.
        #expect(packages.policies == [true, true])
    }

    @Test("A later update that fails leaves the versions that an earlier one installed")
    func rollBackAfterEarlierUpdate() async throws {
        let packages = try PackageHost()
        defer { packages.setup.remove() }
        packages.offer(["openvswitch-switch": "3.7.1-3", "openvswitch-common": "3.7.1-3", "ovn-host": "26.03.3-0"])
        packages.change {
            // OVN's update would bring it along, if Open vSwitch weren't updated first.
            $0.alsoPlanned = "Inst openvswitch-common [3.7.1-2] (3.7.1-3 Ubuntu:26.04 [amd64])\n"
            $0.failing = ["--only-upgrade ovn-host"]
        }
        await #expect(throws: HostSetupInstaller.Interrupted.self) { try await packages.installer.run(.everything) }
        #expect(
            packages.commands.contains(
                Self.apt + "--allow-downgrades ovn-host=26.03.0-2 openvswitch-common=3.7.1-3"))
    }

    @Test(
        "FRR goes back when a BGP session doesn't return, and that only worked when the session is there again",
        arguments: [true, false])
    func lostSession(returns: Bool) async throws {
        let packages = try PackageHost()
        defer { packages.setup.remove() }
        packages.offer(["frr": "10.5.1-1ubuntu4.1"])
        packages.change {
            $0.sessionAfterRestart = "Active"
            $0.sessionAfterGoingBack = returns ? "Established" : "Active"
        }
        let failure = await #expect(throws: HostSetupInstaller.Failure.self) {
            try await packages.installer.run(.everything)
        }
        guard case .failed(_, _, let wasUndone) = failure else { return #expect(Bool(false), "\(failure as Any)") }
        #expect(wasUndone == returns)
        #expect(packages.commands.contains(Self.apt + "--allow-downgrades frr=10.5.1-1ubuntu4"))
        // Without the session, the host still needs somebody's attention.
        let owed = HostSetupRecord.read(from: packages.host).unfinishedRestarts
        #expect(owed == (returns ? [] : ["frr.service"]))
    }

    @Test("FRR isn't updated while it doesn't answer, and isn't blamed for a session that was down before")
    func sessionDownBefore() async throws {
        let packages = try PackageHost()
        defer { packages.setup.remove() }
        packages.offer(["frr": "10.5.1-1ubuntu4.1"])
        // Without an answer from FRR nobody could tell, so nothing starts.
        packages.change { ($0.session, $0.commands) = ("", []) }
        await #expect(throws: HostSetupInstaller.Failure.self) { try await packages.installer.run(.everything) }
        #expect(!packages.commands.contains { $0.contains("restart") })

        packages.change { ($0.session, $0.sessionAfterRestart) = ("Active", "Active") }
        #expect(try await packages.installer.run(.everything).map(\.id) == ["frr-update"])
    }

    @Test("A BGP session that comes up while apt runs has to return too")
    func sessionDuringUpdate() async throws {
        let packages = try PackageHost()
        defer { packages.setup.remove() }
        packages.offer(["frr": "10.5.1-1ubuntu4.1"])
        packages.change {
            ($0.session, $0.sessionAfterUpdate, $0.sessionAfterRestart) = ("Active", "Established", "Active")
        }
        await #expect(throws: HostSetupInstaller.Failure.self) { try await packages.installer.run(.everything) }
        #expect(packages.commands.contains(Self.apt + "--allow-downgrades frr=10.5.1-1ubuntu4"))
    }

    @Test("A lost BGP session is noticed when FRR stops answering while apt runs")
    func silentAfterUpdate() async throws {
        let packages = try PackageHost()
        defer { packages.setup.remove() }
        packages.offer(["frr": "10.5.1-1ubuntu4.1"])
        packages.change { ($0.sessionAfterUpdate, $0.sessionAfterRestart) = ("", "Active") }
        await #expect(throws: HostSetupInstaller.Failure.self) { try await packages.installer.run(.everything) }
        #expect(packages.commands.contains(Self.apt + "--allow-downgrades frr=10.5.1-1ubuntu4"))
    }

    @Test("Without systemd, Strato can't load new versions and leaves the packages alone")
    func withoutSystemd() async throws {
        let packages = try PackageHost()
        defer { packages.setup.remove() }
        packages.offer(["frr": "10.5.1-1ubuntu4.1"])
        try packages.replaceProgram(.ovn)
        try packages.setup.write("systemd = no\n", to: HostSetupOptions.path)
        try packages.setup.write("", to: "/var/lib/apt/periodic/update-success-stamp")
        let report = try await packages.plan()
        #expect(report.changes.filter(\.updatesPackages).isEmpty)
        #expect(report.optionalPackagesCheckedAt == nil)
    }

    @Test("A reload of Open vSwitch that doesn't work becomes a restart")
    func reloadFails() async throws {
        let packages = try PackageHost()
        defer { packages.setup.remove() }
        packages.offer(["openvswitch-switch": "3.7.1-3"])
        packages.change { $0.failing = ["systemctl reload"] }
        _ = try await packages.installer.run(.everything)
        #expect(packages.commands.contains("systemctl restart openvswitch-switch.service"))
        #expect(packages.commands.last?.hasSuffix("flow-restore-wait") == true)
    }

    @Test("A policy of the host's own comes back afterwards, also when an interrupted run left Strato's")
    func servicePolicy() async throws {
        let packages = try PackageHost()
        defer { packages.setup.remove() }
        packages.offer(["openvswitch-switch": "3.7.1-3"])
        try packages.setup.write("#!/bin/sh\nexit 101\n", to: HostSetupPaths.servicePolicy)
        _ = try await packages.installer.run(.everything)
        #expect(packages.policies == [true])
        #expect(try packages.setup.text(HostSetupPaths.servicePolicy) == "#!/bin/sh\nexit 101\n")
        #expect(!packages.setup.host.exists(HostSetupPaths.ownServicePolicy))

        packages.offer(["frr": "10.5.1-1ubuntu4.1"])
        try packages.setup.write("own", to: HostSetupPaths.ownServicePolicy)
        try packages.setup.write(HostSetupFiles.servicePolicy, to: HostSetupPaths.servicePolicy)
        _ = try await packages.installer.run(.everything)
        #expect(try packages.setup.text(HostSetupPaths.servicePolicy) == "own")
        #expect(!packages.setup.host.exists(HostSetupPaths.ownServicePolicy))

        // Somebody wrote a new one since the interrupted run, and both stay.
        packages.offer(["openvswitch-switch": "3.7.1-4"])
        try packages.setup.write("older", to: HostSetupPaths.ownServicePolicy)
        packages.forgetPolicies()
        await #expect(throws: HostSetupInstaller.Failure.self) { try await packages.installer.run(.everything) }
        #expect(packages.policies.isEmpty)
        #expect(try packages.setup.text(HostSetupPaths.servicePolicy) == "own")
        #expect(try packages.setup.text(HostSetupPaths.ownServicePolicy) == "older")
    }

    @Test("The report says how old apt's lists are")
    func packagesCheckedAt() async throws {
        let packages = try PackageHost()
        defer { packages.setup.remove() }
        #expect(try await packages.plan().optionalPackagesCheckedAt == nil)
        // Newer, because a try that failed changes it too.
        try packages.setup.write("", to: "/var/lib/apt/lists/partial/file")
        try packages.setup.write("", to: "/var/lib/apt/periodic/update-success-stamp")
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        try FileManager.default.setAttributes(
            [.modificationDate: date],
            ofItemAtPath: packages.setup.root + "/var/lib/apt/periodic/update-success-stamp")
        #expect(try await packages.plan().packagesCheckedAt.date == date)
    }

    @Test("The policy holds back Open vSwitch only, and only while Strato updates it", arguments: [true, false])
    func policyScript(isSettingUp: Bool) async throws {
        let directory = try makePolicy()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        for (service, held) in [
            ("openvswitch-switch", true), ("ovs-vswitchd.service", true), ("ovsdb-server", true),
            ("ovn-controller", false), ("frr", false), ("ssh", false),
        ] {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["\(directory)/policy", service, "restart"]
            process.environment = isSettingUp ? [HostSetupFiles.servicePolicyVariable: "1"] : [:]
            try process.run()
            process.waitUntilExit()
            #expect(process.terminationStatus == (held && isSettingUp ? 101 : 0), "\(service)")
        }
    }

    @Test("Strato's policy asks the one that the host had")
    func policyDelegates() throws {
        let directory = try makePolicy()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        try installScript(
            "#!/bin/sh\n[ \"$1 $2\" = \"ssh restart\" ] && exit 104\n",
            at: directory + "/policy-rc.d.before-strato")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["\(directory)/policy", "ssh", "restart"]
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 104)
    }

    private func makePolicy() throws -> String {
        let directory = NSTemporaryDirectory() + "strato-policy-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        try HostSetupFiles.servicePolicy.write(toFile: directory + "/policy", atomically: true, encoding: .utf8)
        return directory
    }
}
