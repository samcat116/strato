import Foundation
import StratoShared
import Testing

@testable import StratoAgentCore

@Suite("Versions of the host's software")
struct DependencyVersionTests {
    private func version(_ text: String) -> SoftwareVersion? { SoftwareVersion(parsing: text) }

    @Test("Versions are read from what the software prints and compared number by number")
    func parsing() {
        #expect(version("26.03.0-21.9.0-88.0-81.10")?.description == "26.03.0")
        #expect(version("26.03.0") == version("26.3"))
        #expect(version("v1.16.2")?.description == "1.16.2")
        #expect(version("1.9.6")! < version("1.16.1")!)
        #expect(version("1.16.2-dev")! > version("1.16.1")!)
        for text in ["", "simulation", "7", ".1.2", "OVN 26.03.0", "99999999999999999999.1"] {
            #expect(version(text) == nil, "\(text)")
        }
    }

    @Test("FRR's minimum is the one its configuration needs")
    func frrMinimum() {
        #expect(DependencyVersionPolicy.frr.minimum == version(FRRVersion.minimum.description))
    }

    // MARK: - OVN

    private func ovn(
        _ host: String, central: String? = nil, health: NodeDependencyFunctionalHealth = .healthy
    ) async -> NodeDependencyInspection {
        await OVNOVSNodeDependencyModule(
            systemd: Units(), ovsVersion: { "3.7.0" }, ovnVersion: { host }, centralVersion: { central },
            functional: { health }
        ).inspect()
    }

    @Test("A host with an OVN that is too old gets no new networking work")
    func oldOVN() async {
        let old = await ovn("25.09.2", central: "26.03.3-21.9.0-88.0-81.10")
        #expect(old.compatibility == .incompatible)
        #expect(old.reason?.code == .incompatibleVersion)
        #expect(old.reason?.message == "This host has OVN 25.09.2, and Strato needs 26.03 or later")
    }

    @Test(
        "The security group bug of the central OVN service is shown, but blocks nothing",
        arguments: ["26.03.0-21.9.0-88.0-81.10", "26.03.2"])
    func knownOVNProblem(central: String) async {
        let affected = await ovn("26.03.0", central: central)
        #expect(affected.isHealthy)
        #expect(affected.reason?.code == .incompatibleVersion)
        #expect(affected.reason?.message.contains("26.03.3 fixes this") == true)
    }

    @Test("Only the central OVN service counts for the security group bug")
    func fixedOVN() async {
        for central in ["26.03.3-21.9.0-88.0-81.10", "26.09.0", nil] {
            let fixed = await ovn("26.03.0", central: central)
            #expect(fixed.isHealthy)
            #expect(fixed.reason == nil)
        }
    }

    @Test("A known problem is added to what the health check already said")
    func combinedReasons() async throws {
        let inspection = await ovn(
            "26.03.0", central: "26.03.0",
            health: .advisory("ovn-appctl is missing", code: .missingBinary))
        let reason = try #require(inspection.reason)
        #expect(inspection.isHealthy)
        #expect(reason.code == .missingBinary)
        #expect(reason.message.hasPrefix("ovn-appctl is missing. The site's central OVN service is version 26.03.0. "))
    }

    // MARK: - FRR, Firecracker, SPIRE

    @Test("An FRR that is too old blocks routing only where the site needs FRR", arguments: [true, false])
    func oldFRR(isRequired: Bool) async {
        let inspection = await FRRDependencyModule(
            systemd: Units(), version: { "9.1.3" },
            expectation: { .init(isRequired: isRequired, peers: ["eth0"]) },
            sessions: { [FRRSession(peer: "eth0", state: "Established")] }, vrrpGroups: { [] }
        ).inspect()
        #expect(inspection.compatibility == (isRequired ? .incompatible : .compatible))
        #expect(inspection.functionalState == .healthy)
        #expect(inspection.reason?.message == "This host has FRR 9.1.3, and Strato needs 10.0 or later")
    }

    @Test(
        "Firecracker blocks sandboxes when it is too old, and only warns about 1.16.0 and 1.16.1",
        arguments: [
            ("1.7.0", false, true), ("1.12.0", true, false), ("1.16.0", true, true), ("1.16.1", true, true),
            ("1.16.2", true, false), ("1.19.0", true, false),
        ])
    func firecracker(version: String, works: Bool, hasReason: Bool) async {
        let inspection = await FirecrackerDependencyModule(
            binaryPath: "/usr/bin/firecracker", socketDirectory: nil, version: { version }, fileSystem: Working()
        ).inspect()
        #expect(inspection.isHealthy == works)
        #expect(inspection.installedVersion == version)
        #expect((inspection.reason != nil) == hasReason)
    }

    @Test("A SPIRE agent that is too old for the server still works, with a warning")
    func oldSPIRE() async {
        func inspect(_ version: String) async -> NodeDependencyInspection {
            await SPIRENodeDependencyModule(
                systemd: Units(), version: { version }, svid: { .ready(expiresAt: Date(timeIntervalSinceNow: 3600)) }
            ).inspect()
        }
        let old = await inspect("1.9.6")
        #expect(old.isHealthy)
        #expect(old.reason?.message.contains("--upgrade-spire-agent") == true)
        #expect(await inspect("1.15.0").reason == nil)
    }

    // MARK: - CoreDNS and Alloy

    @Test("CoreDNS is unhealthy only when networks go without a resolver")
    func coreDNS() async {
        func inspect(_ status: CoreDNSDependencyModule.Status) async -> NodeDependencyInspection {
            await CoreDNSDependencyModule(version: { "1.12.0" }, status: { status }).inspect()
        }
        for status in [CoreDNSDependencyModule.Status.idle, .serving] {
            let inspection = await inspect(status)
            #expect(inspection.isHealthy && inspection.isNeeded)
            #expect(inspection.reason == nil)
        }
        #expect(await inspect(.notNeeded).isNeeded == false)
        #expect(await inspect(.missing).reason?.code == .missingBinary)
        #expect(await inspect(.unusable).functionalState == .unhealthy)
        #expect(await inspect(.failing(count: 4)).reason?.message.contains("4 failed starts") == true)
        let unconfigured = await inspect(.unconfigured(reason: "disk full"))
        #expect(unconfigured.functionalState == .unhealthy)
        #expect(unconfigured.reason?.message.hasSuffix("out of date: disk full") == true)
        #expect(
            CoreDNSDependencyModule(version: { nil }, status: { .missing }).affectedCapabilities.isEmpty)
    }

    private func alloy(_ units: [String: String], isOldServiceOurs: Bool = false) async -> NodeDependencyInspection {
        await AlloyDependencyModule(
            systemd: Units(states: units), isOldServiceOurs: { isOldServiceOurs }, version: { $0 }
        ).inspect()
    }

    @Test("A host without Strato's Alloy doesn't need one, even if it runs another")
    func noAlloy() async {
        let none = await alloy([:])
        #expect(!none.isNeeded)
        let someoneElses = await alloy(["alloy.service": "failed"])
        #expect(!someoneElses.isNeeded)
        #expect(someoneElses.installedVersion == nil)
    }

    @Test("Alloy is found under its new and its old service name")
    func alloyNames() async {
        let new = await alloy(
            ["strato-alloy.service": "active", "alloy.service": "failed", "spiffe-helper.service": "active"],
            isOldServiceOurs: true)
        #expect(new.isHealthy && new.isNeeded)
        #expect(new.installedVersion == "strato-alloy.service")
        let old = await alloy(
            ["alloy.service": "active", "spiffe-helper.service": "active"], isOldServiceOurs: true)
        #expect(old.isHealthy && old.isNeeded)
        #expect(old.installedVersion == "alloy.service")

        #expect(AlloyDependencyModule.isOurs(unitFile: "[Unit]\nDescription=Grafana Alloy (Strato host telemetry)\n"))
        #expect(!AlloyDependencyModule.isOurs(unitFile: "[Unit]\nDescription=Vendor-agnostic OpenTelemetry\n"))
    }

    @Test("A stopped Alloy, or a stopped or missing spiffe-helper, says what no longer works")
    func stoppedAlloy() async {
        let stopped = await alloy(["strato-alloy.service": "inactive", "spiffe-helper.service": "active"])
        #expect(stopped.functionalState == .unhealthy)
        #expect(
            stopped.reason?.message
                == "strato-alloy.service is inactive, so this host's metrics and logs don't reach Strato")
        let helper = await alloy(["strato-alloy.service": "active", "spiffe-helper.service": "failed"])
        #expect(helper.functionalState == .unhealthy)
        #expect(helper.reason?.code == .failedUnit)
        let noHelper = await alloy(["strato-alloy.service": "active"])
        #expect(noHelper.functionalState == .unhealthy)
        #expect(noHelper.reason?.code == .missingUnit)
        #expect(noHelper.reason?.message.contains("spiffe-helper.service is not installed") == true)
    }

    @Test("CoreDNS and Alloy are reported only to a control plane that knows them")
    func protocolCapability() throws {
        for id in [NodeDependencyID.coredns, .alloy] {
            let observation = NodeDependencyObservation(
                id: id, role: .telemetry, desiredState: .required, ownership: .observeOnly,
                supervisorState: .active, compatibility: .compatible, functionalState: .healthy, checkedAt: Date(),
                affectedCapabilities: [])
            #expect(NodeDependencyObservation.reportable([observation], agreedCapabilities: nil).isEmpty)
            #expect(
                NodeDependencyObservation.reportable(
                    [observation], agreedCapabilities: [AgentProtocolCompatibility.hostRuntimeDependencies]
                ).isEmpty)
            #expect(
                NodeDependencyObservation.reportable(
                    [observation], agreedCapabilities: [AgentProtocolCompatibility.companionDependencies]
                ) == [observation])
            // The control plane stores and serves it as JSON.
            let json = try JSONEncoder().encode(observation)
            #expect(try JSONDecoder().decode(NodeDependencyObservation.self, from: json) == observation)
        }
        #expect(AgentProtocolCompatibility.localOffer.capabilities.contains("node-dependency/companion-software-v1"))
    }
}

/// Every unit is active, or only the given ones exist.
private struct Units: SystemdControlling {
    var states: [String: String]?

    func inspect(unit: String) async -> SystemdUnitObservation {
        let state = states.map { $0[unit] } ?? "active"
        return SystemdUnitObservation(
            name: unit, loadState: state == nil ? "not-found" : "loaded", activeState: state ?? "inactive",
            subState: "", unitFileState: "enabled")
    }

    func discoverFirst(units: [String]) async -> SystemdUnitObservation { await inspect(unit: units[0]) }
}

private struct Working: HostRuntimeFileSystem {
    func directory(atPath path: String) -> (isDirectory: Bool, device: UInt64)? { (true, 1) }
    func isReadOnlyFilesystem(atPath path: String) -> Bool { false }
    func probeWrite(inDirectory directory: String) -> String? { nil }
    func exists(atPath path: String) -> Bool { true }
    func isExecutableFile(atPath path: String) -> Bool { true }
    func isReadWritable(atPath path: String) -> Bool { true }
}
