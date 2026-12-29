import Foundation
import StratoShared
import Testing

@testable import StratoAgentCore

@Suite("Running dependency versions")
struct RunningDependencyVersionTests {
    private struct ActiveUnits: SystemdControlling {
        func inspect(unit: String) async -> SystemdUnitObservation {
            .init(name: unit, loadState: "loaded", activeState: "active", subState: "running", unitFileState: "enabled")
        }

        func discoverFirst(units: [String]) async -> SystemdUnitObservation {
            await inspect(unit: units[0])
        }
    }

    private struct ZebraVersionCommand: NodeDependencyCommandExecuting {
        let text: String
        var status: Int32 = 0

        func execute(_ command: BoundedHostCommand) async throws -> ProcessResult {
            #expect(command.executable == "/usr/bin/vtysh")
            #expect(command.arguments == ["-d", "zebra", "-c", "show version"])
            #expect(command.timeout == .seconds(3))
            return .init(terminationStatus: status, standardOutput: Data(text.utf8), standardError: Data())
        }
    }

    @Test("FRR selects the zebra daemon and reads its version, not vtysh's")
    func zebraVersion() async {
        let running = FRRHost(executor: ZebraVersionCommand(text: "FRRouting 9.1.3 (host) on Linux(6.8.0).\n"))
        #expect(await running.runningVersion() == "9.1.3")
        let failure = FRRHost(
            executor: ZebraVersionCommand(text: "FRRouting 10.3.2 (host) on Linux(6.8.0).", status: 1))
        #expect(await failure.runningVersion() == nil)
        let invalid = FRRHost(executor: ZebraVersionCommand(text: "vtysh version 10.3.2"))
        #expect(await invalid.runningVersion() == nil)
    }

    @Test("FRR judges the daemon instead of the upgraded package")
    func frr() async {
        let inspected = await FRRDependencyModule(
            systemd: ActiveUnits(), version: { "10.5.1" }, runningVersion: { "9.1.3" },
            expectation: { .init(isRequired: true, peers: ["eth0"]) },
            sessions: { [.init(peer: "eth0", state: "Established")] }, vrrpGroups: { [] }
        ).inspect()
        #expect(inspected.installedVersion == "10.5.1")
        #expect(inspected.daemonVersion == "9.1.3")
        #expect(inspected.compatibility == .incompatible)
        #expect(inspected.functionalState == .healthy)
        #expect(inspected.reason?.message.contains("Strato needs 10.0") == true)
        #expect(inspected.reason?.message.contains("planned restart") == true)
    }

    @Test("OVS and OVN report individual live versions and retain compatibility refusals")
    func ovn() async {
        let inspected = await OVNOVSNodeDependencyModule(
            systemd: ActiveUnits(), ovsVersion: { "3.7.0" }, ovnVersion: { "26.03.3" },
            ovsRunningVersion: { "3.6.1" }, ovnRunningVersion: { "25.09.2" },
            centralVersion: { "26.03.3" }, functional: { .healthy }
        ).inspect()
        #expect(inspected.installedVersion == "OVS 3.7.0, OVN 26.03.3")
        #expect(inspected.daemonVersion == "OVS 3.6.1, OVN 25.09.2")
        #expect(inspected.compatibility == .incompatible)
        #expect(inspected.reason?.message.contains("Strato needs 26.03") == true)
        #expect(inspected.reason?.message.contains("OVS 3.6.1 is running but 3.7.0 is installed") == true)
        #expect(
            inspected.reason?.message.contains("OVN controller 25.09.2 is running but 26.03.3 is installed") == true)
    }

    @Test("SPIRE version drift and a known warning do not withdraw valid identity")
    func spire() async {
        let inspected = await SPIRENodeDependencyModule(
            systemd: ActiveUnits(), version: { "1.16.1" }, runningVersion: { "1.14.0" },
            svid: { .ready(expiresAt: Date(timeIntervalSinceNow: 3600)) }
        ).inspect()
        #expect(inspected.daemonVersion == "1.14.0")
        #expect(inspected.isHealthy)
        #expect(inspected.reason?.message.contains("--upgrade-spire-agent") == true)
        #expect(inspected.reason?.message.contains("planned restart") == true)
    }

    @Test("CoreDNS and Alloy report usable restart advisories")
    func companions() async {
        let dns = await CoreDNSDependencyModule(
            version: { "1.15.0" }, runningVersion: { "1.12.0" }, status: { .serving }
        ).inspect()
        let alloy = await AlloyDependencyModule(
            systemd: ActiveUnits(), isOldServiceOurs: { false }, version: { _ in "1.23.0" },
            runningVersion: { service in
                #expect(service == "strato-alloy.service")
                return "1.17.1"
            }
        ).inspect()
        for (inspection, running) in [(dns, "1.12.0"), (alloy, "1.17.1")] {
            #expect(inspection.daemonVersion == running)
            #expect(inspection.isHealthy)
            #expect(inspection.reason?.message.contains("planned restart") == true)
        }
    }

    @Test("Unknown live versions and equivalent numeric spellings are not restart advisories")
    func noInventedVersion() async {
        let unknown = await CoreDNSDependencyModule(
            version: { "1.15.0" }, runningVersion: { nil }, status: { .idle }
        ).inspect()
        #expect(unknown.installedVersion == "1.15.0")
        #expect(unknown.daemonVersion == nil)
        #expect(unknown.reason == nil)
        let same = await CoreDNSDependencyModule(
            version: { "1.15.0" }, runningVersion: { "1.15" }, status: { .serving }
        ).inspect()
        #expect(same.daemonVersion == "1.15")
        #expect(same.reason == nil)
    }

    @Test("A container identity source never invokes a local running-version probe")
    func externalIdentity() async {
        let inspected = await SPIRENodeDependencyModule(
            systemd: ActiveUnits(), source: .files, version: { "1.16.1" },
            runningVersion: {
                Issue.record("Must not query a daemon for a file identity source")
                return "1.12.0"
            },
            svid: { .ready(expiresAt: Date(timeIntervalSinceNow: 3600)) }
        ).inspect()
        #expect(inspected.installedVersion == nil)
        #expect(inspected.daemonVersion == nil)
    }
}
